import AppKit
import BatonPlaybackKit
import SwiftUI

/// The full in-app music player: search + browse (albums / artists / playlists /
/// liked), inline ratings, playlist management, and a persistent now-playing bar.
/// Hosted both in the pop-out `MusicWindowView` and reachable from the left rail.
/// Gated on a configured connection.
struct MusicView: View {
    @Environment(MusicModel.self) private var model
    @Environment(BatonCommandRouter.self) private var router
    @State private var tab: MusicTab = .home
    @State private var path = NavigationPath()
    @State private var newPlaylistName = ""
    @State private var showingNewPlaylist = false
    @State private var showFullScreen = false
    @State private var paletteLoader = ArtworkPaletteLoader()
    // Playlists tab filter/sort.
    @State private var playlistSearch = ""
    @State private var playlistSort: PlaylistSort = .name
    @State private var playlistSortAscending = true
    @State private var hideEmptyPlaylists = false
    @State private var albumSearch = ""
    @State private var albumSortAscending = true
    /// Album attribute filters (over the loaded set): genre + liked-only.
    @State private var albumGenreFilter: String?
    @State private var albumLikedOnly = false
    // List ⇄ Grid layout per browse screen (Albums / Playlists default to grid).
    @AppStorage(BrowseScreen.album.layoutKey) private var albumLayout: MusicBrowseLayout = .grid
    @AppStorage(ArtistHeuristics.hideAutoImportsKey) private var hideAutoImports = false
    @AppStorage(BrowseScreen.playlist.layoutKey) private var playlistLayout: MusicBrowseLayout = .grid
    /// Collapse the left rail to an icons-only strip. Persisted.
    @AppStorage("tonebox.music.railCollapsed") private var railCollapsed = false
    /// Sidebar sections the user has hidden (comma-separated `MusicTab` raw values). Home is never
    /// hideable, and hidden sections stay reachable from the Go menu.
    @AppStorage("baton.sidebar.hiddenTabs") private var hiddenTabsCSV = ""
    /// The library-error banner text the user has dismissed (hidden until a *different* error occurs).
    @State private var dismissedError: String?
    /// Keyboard-nav focus row in the Albums list layout (↑/↓ move, Return opens).
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var albumKbIndex: Int?
    /// Measured width of the album grid, so keyboard up/down can move by a real row.
    @State private var gridWidth: CGFloat = 0
    /// Close action for the pop-out window (nil inline). Drives the rail's close button.
    @Environment(\.musicWindowClose) private var windowClose
    @State private var closeHovering = false
    /// Player accents resolve against the same appearance as the artwork backdrop.
    @Environment(\.colorScheme) private var colorScheme

    // Multi-select for the Albums / Playlists browse tabs (shared model + bar).
    @State private var albumSel = MusicMultiSelect()
    @State private var playlistSel = MusicMultiSelect()
    @State private var showAlbumRemoveConfirm = false
    @State private var showPlaylistDeleteConfirm = false
    @FocusState private var albumFilterFocused: Bool
    @FocusState private var playlistFilterFocused: Bool

    /// Whether the user is currently typing in a text field anywhere in the app.
    ///
    /// A focused SwiftUI `TextField` on macOS makes the window's shared field editor (an
    /// `NSTextView`) the first responder, so this is the reliable cross-window test. Used to keep
    /// the global Space = Play/Pause handler from stealing the space bar mid-word — SwiftUI hands
    /// the key to the focusable *ancestor* before the focused text field, so the handler has to
    /// stand down explicitly.
    static var isEditingText: Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        if responder is NSTextView { return true }
        // A plain NSTextField that is its own responder (no field editor yet).
        if let field = responder as? NSTextField { return field.isEditable }
        return false
    }

    @ViewBuilder
    private func playlistListRow(_ playlist: NavidromePlaylist) -> some View {
        MusicPlaylistRow(
            playlist: playlist,
            isSelected: playlistSel.contains(playlist.id),
            onToggleSelect: { playlistSel.clicked(playlist.id, ordered: orderedPlaylistIDs) }
        ) {
            Task { await library.deletePlaylist(id: playlist.id) }
        }
        .dropDestination(for: SongDragPayload.self) { payloads, _ in
            addDraggedSongs(payloads, to: playlist)
        }
    }

    @ViewBuilder
    private func playlistGridCell(_ playlist: NavidromePlaylist) -> some View {
        PlaylistGridCell(
            playlist: playlist,
            isSelected: playlistSel.contains(playlist.id),
            onToggleSelect: { playlistSel.clicked(playlist.id, ordered: orderedPlaylistIDs) }
        ) {
            Task { await library.deletePlaylist(id: playlist.id) }
        }
        .dropDestination(for: SongDragPayload.self) { payloads, _ in
            addDraggedSongs(payloads, to: playlist)
        }
    }

    /// How many cards fit across, for grid keyboard navigation.
    ///
    /// Mirrors `GridItem(.adaptive(minimum: 220), spacing: 12)` — the single place that
    /// number is written down otherwise. If the grid's minimum changes and this does not,
    /// up/down will move by the wrong number of cards, which is subtle and maddening; the
    /// constant is named here so the two are edited together.
    static func gridColumns(forWidth width: CGFloat, minimum: CGFloat = 220, spacing: CGFloat = 12) -> Int {
        guard width > 0 else { return 1 }
        return max(1, Int((width + spacing) / (minimum + spacing)))
    }

    /// Adds dropped tracks to a playlist, and says so.
    ///
    /// A drop with no feedback is indistinguishable from a drop that missed — the rows do
    /// not visibly change, because the playlist you dropped onto is not the one you are
    /// looking at. The toast is the confirmation.
    @discardableResult
    private func addDraggedSongs(_ payloads: [SongDragPayload], to playlist: NavidromePlaylist) -> Bool {
        let ids = payloads.flatMap(\.ids)
        guard !ids.isEmpty else { return false }
        Task {
            await library.addToPlaylist(id: playlist.id, songIDs: ids)
            await library.loadPlaylists()
            model.music.postToast(
                ids.count == 1 ? "Added to “\(playlist.name)”" : "Added \(ids.count) songs to “\(playlist.name)”",
                symbol: "music.note.list"
            )
        }
        return true
    }

    private var orderedAlbumIDs: [String] { filteredAlbums.map(\.id) }
    private var selectedAlbums: [NavidromeAlbum] { filteredAlbums.filter { albumSel.contains($0.id) } }
    private var orderedPlaylistIDs: [String] { filteredPlaylists.map(\.id) }
    private var selectedPlaylists: [NavidromePlaylist] { filteredPlaylists.filter { playlistSel.contains($0.id) } }

    /// Albums after the tab's filter (name / artist) + direction. Field order comes
    /// from the server fetch (AlbumSort); the direction toggle reverses the result.
    private var filteredAlbums: [NavidromeAlbum] {
        let q = albumSearch.trimmingCharacters(in: .whitespaces).lowercased()
        var list = library.albums
        if hideAutoImports {
            list = list.filter { !ArtistHeuristics.isAutoImportAlbum(name: $0.name, artist: $0.artist) }
        }
        if !q.isEmpty {
            list = list.filter { $0.name.lowercased().contains(q) || ($0.artist ?? "").lowercased().contains(q) }
        }
        if albumLikedOnly { list = list.filter { library.isLiked(id: $0.id, isLiked: $0.isLiked) } }
        if let albumGenreFilter {
            list = list.filter { album in
                let genres = album.genres.isEmpty ? [album.genre].compactMap { $0 } : album.genres
                return genres.contains { $0.caseInsensitiveCompare(albumGenreFilter) == .orderedSame }
            }
        }
        if !albumSortAscending { list.reverse() }
        return list
    }

    /// Distinct genres across the loaded albums, for the album genre filter (empty ⇒ hidden).
    private var albumGenres: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for album in library.albums {
            let genres = album.genres.isEmpty ? [album.genre].compactMap { $0 } : album.genres
            for g in genres where !g.isEmpty && seen.insert(g.lowercased()).inserted { out.append(g) }
        }
        return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var albumFiltersActive: Bool { albumLikedOnly || albumGenreFilter != nil }

    @ViewBuilder private var albumFilterMenu: some View {
        Menu {
            Toggle("Liked only", isOn: $albumLikedOnly)
            if !albumGenres.isEmpty {
                Picker("Genre", selection: $albumGenreFilter) {
                    Text("Any genre").tag(String?.none)
                    ForEach(albumGenres, id: \.self) { g in Text(g).tag(String?.some(g)) }
                }
            }
            Divider()
            Button("Clear Filters") { albumLikedOnly = false; albumGenreFilter = nil }
                .disabled(!albumFiltersActive)
        } label: {
            Image(systemName: albumFiltersActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .foregroundStyle(albumFiltersActive ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Filter albums")
        .accessibilityLabel("Filter albums")
    }
    /// Shared namespace so the mini-bar artwork morphs into the full-screen hero.
    @Namespace private var artNamespace

    enum PlaylistSort: String, CaseIterable, Identifiable, MusicSortField {
        case name, tracks
        var id: String { rawValue }
        var label: String {
            switch self {
            case .name: "Name"
            case .tracks: "Track count"
            }
        }
    }

    /// Playlists after the tab's search / hide-empty / sort controls are applied.
    private var filteredPlaylists: [NavidromePlaylist] {
        var list = model.musicLibrary.playlists
        let query = playlistSearch.trimmingCharacters(in: .whitespaces).lowercased()
        if !query.isEmpty { list = list.filter { $0.name.lowercased().contains(query) } }
        if hideEmptyPlaylists { list = list.filter { $0.songCount > 0 } }
        switch playlistSort {
        case .name: list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .tracks: list.sort { $0.songCount < $1.songCount }
        }
        if !playlistSortAscending { list.reverse() }
        return list
    }

    enum MusicTab: String, CaseIterable, Identifiable {
        case home, search, mixes, albums, artists, playlists, starred, later, clippings, books, history, podcasts, radio, downloads, addedMusic, folders
        var id: String {
            rawValue
        }

        var label: String {
            switch self {
            case .home: "Home"
            case .search: "Search"
            case .mixes: "Mixes"
            case .albums: "Albums"
            case .artists: "Artists"
            case .playlists: "Playlists"
            case .starred: "Liked"
            case .later: "Later"
            case .clippings: "Clippings"
            case .books: "Books"
            case .history: "History"
            case .podcasts: "Podcasts"
            case .radio: "Radio"
            case .downloads: "Downloads"
            case .addedMusic: "Added Music"
            case .folders: "Folders"
            }
        }

        var icon: String {
            switch self {
            case .home: "house.fill"
            case .search: "magnifyingglass"
            case .mixes: "square.grid.2x2.fill"
            case .albums: "square.stack"
            case .artists: "music.mic"
            case .playlists: "music.note.list"
            case .starred: "heart"
            case .later: "bookmark"
            case .clippings: "waveform.circle"
            case .books: "books.vertical"
            case .history: "clock.arrow.circlepath"
            case .podcasts: "mic.fill"
            case .radio: "dot.radiowaves.left.and.right"
            case .downloads: "arrow.down.circle"
            case .addedMusic: "laptopcomputer"
            case .folders: "folder"
            }
        }

        /// The ⌘-number this section answers to in the **Go** menu, or nil for the ones that
        /// have none (macOS is happy with shortcut-less menu items).
        ///
        /// Keyed on the case rather than on a position in a list, so building the menu from
        /// `allCases` — which is what makes every section reachable — cannot silently move
        /// ⌘8 off History and onto something else. The nine that had a number keep it.
        var goShortcut: KeyEquivalent? {
            switch self {
            case .home: "1"
            case .search: "2"
            case .mixes: "3"
            case .albums: "4"
            case .artists: "5"
            case .playlists: "6"
            case .starred: "7"
            case .history: "8"
            case .later: "9"
            case .clippings, .books, .podcasts, .radio, .downloads, .addedMusic, .folders: nil
            }
        }
    }

    private var library: MusicLibraryStore {
        model.musicLibrary
    }

    /// Resolve a "Playing from" deep link to its detail page: switch to the matching section and
    /// push the album / playlist / artist. Prefers the already-loaded collection; falls back to a
    /// fetch (playlists) or a minimal stub whose detail view refetches its contents by id.
    @MainActor
    private func navigateToSource(_ source: StreamingPlaybackController.QueueSource) async {
        guard let id = source.id else { return }
        switch source.kind {
        case .album:
            let album = library.albums.first { $0.id == id } ?? NavidromeAlbum(id: id, name: source.label)
            tab = .albums; path = NavigationPath(); path.append(album)
        case .artist:
            let artist = library.artists.first { $0.id == id } ?? NavidromeArtist(id: id, name: source.label)
            tab = .artists; path = NavigationPath(); path.append(artist)
        case .playlist:
            var playlist = library.playlists.first { $0.id == id }
            if playlist == nil { playlist = await library.playlist(id: id) }
            guard let playlist else { return }
            tab = .playlists; path = NavigationPath(); path.append(playlist)
        case .folder:
            tab = .folders; path = NavigationPath(); path.append(NavidromeFolder(id: id, name: source.label))
        case .radio, .search, .liked, .song:
            break
        }
    }

    private var nowPlayingCoverURL: URL? {
        // Prefers a direct artwork URL (podcasts) over the Subsonic cover id, matching the
        // full-screen / mini-player surfaces, so the window color wash tracks podcasts too.
        model.music.nowPlaying?.displayArtworkURL(size: ArtworkColorExtractor.coverSize) { id, size in
            library.coverArtURL(id: id, size: size)
        }
    }

    /// Whether the window shows its sections at all. With no music server it used to show only
    /// "connect a server", which also hid Clippings, and Clippings needs no server: a kept
    /// reading or a narrated book plays from disk (document clippings, F1). So the sections show
    /// whenever there is something offline to show; a brand-new install with nothing still gets
    /// the single connect screen.
    static func showsSections(serverConfigured: Bool, hasClippings: Bool, documentsOn: Bool) -> Bool {
        serverConfigured || hasClippings || documentsOn
    }

    /// The sections that work with no music server. Everything else shows the connect prompt in
    /// its place, so the rail stays the same shape. Books play from disk as clippings do.
    /// Added Music plays from disk too (specs/add-music.md).
    static func worksWithoutServer(_ tab: MusicTab) -> Bool { tab == .clippings || tab == .books || tab == .addedMusic }

    private var showsSections: Bool {
        Self.showsSections(serverConfigured: library.isConfigured,
                           hasClippings: !model.clippings.items.isEmpty || !model.addedMusic.items.isEmpty,
                           documentsOn: model.documentsSwitch.isOn)
    }

    var body: some View {
        Group {
            if showsSections {
                ZStack {
                    // Whole-window color-from-artwork wash (Plexamp UltraBlur), tinted
                    // from the now-playing track; frosted so lists stay readable.
                    AdaptiveBackdrop(palette: paletteLoader.palette)
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            sidebar
                            Divider()
                            NavigationStack(path: $path) {
                                content
                                    // Recorded here rather than at the cell, because the
                                    // cells are plain `NavigationLink(value:)` shared by
                                    // every browser — a link navigates without telling
                                    // anyone, which is why Search had no memory of what it
                                    // found. Gated on the Search tab so opening an album
                                    // from Albums doesn't fill the list with everything.
                                    .navigationDestination(for: NavidromeAlbum.self) { album in
                                        MusicAlbumDetail(album: album)
                                            .task { if tab == .search { model.searchRecents.record(album: album) } }
                                    }
                                    .navigationDestination(for: NavidromeArtist.self) { artist in
                                        MusicArtistDetail(artist: artist)
                                            .task { if tab == .search { model.searchRecents.record(artist: artist) } }
                                    }
                                    .navigationDestination(for: NavidromePlaylist.self) {
                                        MusicPlaylistDetail(playlist: $0)
                                    }
                                    .navigationDestination(for: MusicMix.self) { MusicMixDetail(mix: $0) }
                                    // Folders recurse: one destination serves the roots and
                                    // every subfolder below them.
                                    .navigationDestination(for: NavidromeFolder.self) {
                                        MusicFolderDetailView(folder: $0)
                                    }
                            }
                            .scrollContentBackground(.hidden)
                        }
                        .musicActionToast()
                        .speechAlertBanner()
                        NowPlayingBar(
                            artNamespace: artNamespace, expanded: showFullScreen,
                            // This bar's backdrop is the ambient-appearance ZStack above
                            // (no `tone:` override), so its accent has to clamp against
                            // whichever wash that actually painted, not always black.
                            accent: paletteLoader.palette.uiAccent(for: .resolved(for: colorScheme))
                        ) {
                            // Pop any drill-down to root so the window-titlebar back
                            // button (which would sit next to the traffic lights and
                            // pop navigation behind the full-screen overlay — a dead
                            // button) isn't shown while the player is up. Keeps the
                            // window controls intact (unlike hiding the whole toolbar).
                            path = NavigationPath()
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.85)) { showFullScreen = true }
                        }
                    }
                    .adaptiveMaterial(Rectangle())
                }
                // Sidebar, browse content and the mini player sit behind the full-screen
                // player. A plain `.overlay` draws over them and leaves them in the
                // accessibility tree, so a VoiceOver swipe still reaches the row that was
                // covered. Same defect `contentState(...)` had (Shared/ContentStateView.swift).
                // `coveringOverlay` is the two halves in one place so the second cannot be
                // forgotten again; see Shared/AccessibleChrome.swift.
                .coveringOverlay(showFullScreen) {
                    FullScreenNowPlaying(isPresented: $showFullScreen, artNamespace: artNamespace)
                        .transition(.opacity)
                        .zIndex(10)
                }
                .onAppear { paletteLoader.update(url: nowPlayingCoverURL) }
                // Key on the song id, not coverArtID: podcast episodes share a nil cover id, so
                // keying on it would leave the window wash stuck between episodes.
                .onChange(of: model.music.nowPlaying?.id) { _, _ in
                    paletteLoader.update(url: nowPlayingCoverURL)
                }
                // Menu-bar navigation (Go / Find / Now Playing) routed via BatonCommandRouter.
                .onChange(of: router.pendingTab) { _, new in
                    guard let new else { return }
                    tab = new
                    path = NavigationPath()
                    router.pendingTab = nil
                }
                // A document sent from the iPhone ("Send to my Mac") opens in
                // Books' import sheet, so arriving brings Books forward.
                .onChange(of: model.documentsSwitch.isOn ? model.documentInbox.arrivals : 0) { old, new in
                    guard new > old else { return }
                    router.pendingTab = .books
                }
                .onChange(of: router.showNowPlayingToken) { _, _ in
                    guard model.music.nowPlaying != nil else { return }
                    path = NavigationPath()
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.85)) { showFullScreen = true }
                }
                // ⌘R — refetch every collection (and radio/podcast stores) for a server whose
                // content changed while Baton was open; the per-tab `if empty` guards otherwise
                // never re-fetch. A toast confirms.
                .onChange(of: router.refreshLibraryToken) { _, _ in
                    dismissedError = nil
                    Task {
                        await library.reloadAll()
                        await model.internetRadio.reload()
                        await model.podcastSubscriptions.refresh()
                        model.music.postToast("Library refreshed", symbol: "arrow.clockwise")
                    }
                }
                // "Playing from" deep link (from the full-screen player) → open the source's detail.
                .onChange(of: router.pendingSourceNavigation) { _, new in
                    guard let source = new else { return }
                    router.pendingSourceNavigation = nil
                    Task { await navigateToSource(source) }
                }
                // Global Space = Play/Pause. Focusable so it receives the key when nothing else
                // holds focus. While the full-screen hero is up it owns Space (its play button has
                // `.keyboardShortcut(.space)`), so this defers to avoid a double-toggle.
                // (menu review #4)
                //
                // The text-field guard is load-bearing, not defensive: `.onKeyPress` on a focusable
                // ancestor sees the key *before* a focused descendant TextField does, so without it
                // every search/filter field silently ate spaces AND toggled playback — "daft punk"
                // typed as "daftpunk" while the music stopped. Verified on-device.
                // Space = play/pause, without `focusEffectDisabled()` on the root.
                //
                // Making the whole window focusable *and* suppressing its focus effect
                // killed the focus ring for every control inside it — so Full Keyboard
                // Access users could tab through the app with no way to see where they
                // were. The zero-size focusable sibling from `FullScreenNowPlaying` gets
                // the key without owning the window's focus appearance.
                //
                // The text-field guard is still load-bearing: `.onKeyPress` on a focusable
                // ancestor sees the key *before* a focused descendant TextField, so
                // without it every search field silently ate spaces AND toggled playback —
                // "daft punk" typed as "daftpunk" while the music stopped.
                .background {
                    Button("Play or Pause") {
                        guard !showFullScreen, !Self.isEditingText, model.music.nowPlaying != nil
                        else { return }
                        model.music.isPlaying ? model.music.pause() : model.music.resume()
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .opacity(0)
                    .accessibilityHidden(true)
                }
            } else {
                MusicNotConnectedView()
            }
        }
        // One live app-wide appearance, including the player. New installs follow System.
        // On the outer `Group`, not inside the `if library.isConfigured` branch where it
        // used to sit. Below the branch it covered the library and not the
        // `MusicNotConnectedView` gate — which is the very first screen a new user sees, so
        // the half that was wrong was the half nobody could miss.
        .batonChrome()
        .frame(minWidth: 520, minHeight: 480)
        // Track inspector (⌘I / "Get Info") — any row or the now-playing surface sets the song.
        .sheet(item: inspectorSongBinding) { song in
            MusicTrackInspector(song: song)
        }
        // "Find more like this" — the outward-facing twin of Start Radio.
        .sheet(item: discoverySeedBinding) { song in
            MusicDiscoveryView(song: song)
        }
        // "Share…": the composer for a link a friend outside the LAN can play.
        .sheet(item: shareSongBinding) { song in
            ShareSongSheet(song: song,
                           coverArtURL: SongSharing.artworkURL(for: song) { id, size in model.musicLibrary.coverArtURL(id: id, size: size) })
        }
        // "Share…" on an album, a playlist or two or more selected songs: one link.
        .sheet(item: shareCollectionBinding) { ShareCollectionSheet(draft: $0) }
        // Add Music (specs/add-music.md): File → Add Music…, or audio files dropped
        // anywhere on the window that does not take a drop of its own. On the outer Group, so it
        // works before any server is set up.
        .sheet(item: Binding(get: { router.pendingAddMusic }, set: { router.pendingAddMusic = $0 })) { request in
            AddMusicSheet(flow: model.makeLibraryImportFlow(), initialFile: request.file) { song in
                model.music.play([song], source: .init(label: song.title, kind: .song))
            }
            .batonChrome()
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let audio = urls.first(where: AddMusicSheet.isAudioFile) else { return false }
            router.pendingAddMusic = AddMusicRequest(file: audio)
            return true
        }
        .onAppear { model.addedMusic.loadIfNeeded() }
    }

    /// Binding into the model's share-collection for the album/playlist/selection composer.
    private var shareCollectionBinding: Binding<CollectionShareDraft?> {
        Binding(get: { model.shareCollection }, set: { model.shareCollection = $0 })
    }

    /// Binding into the model's share-song for the "Share…" composer.
    private var shareSongBinding: Binding<NavidromeSong?> {
        Binding(get: { model.shareSong }, set: { model.shareSong = $0 })
    }

    /// Binding into the model's discovery seed for the "Find more like this" sheet.
    private var discoverySeedBinding: Binding<NavidromeSong?> {
        Binding(get: { model.discoverySeed }, set: { model.discoverySeed = $0 })
    }

    /// Binding into the model's inspector-song for the ⌘I "Get Info" sheet.
    private var inspectorSongBinding: Binding<NavidromeSong?> {
        Binding(get: { model.inspectorSong }, set: { model.inspectorSong = $0 })
    }

    /// Left navigation rail — sections + selection highlight. Collapses to an
    /// icons-only strip to save space; collapse toggle pinned top-right.
    /// Sections the user has hidden from the rail (Home is never hideable).
    private var hiddenTabs: Set<MusicTab> {
        Set(hiddenTabsCSV.split(separator: ",").compactMap { MusicTab(rawValue: String($0)) })
    }

    /// The rail's visible sections — all minus the hidden ones.
    private var visibleTabs: [MusicTab] {
        let hidden = hiddenTabs
        return MusicTab.allCases.filter { !hidden.contains($0) }
    }

    /// Hide a section from the rail; if it was selected, fall back to Home.
    private func hideTab(_ item: MusicTab) {
        guard item != .home else { return }
        var hidden = hiddenTabs
        hidden.insert(item)
        hiddenTabsCSV = MusicTab.allCases.filter { hidden.contains($0) }.map(\.rawValue).joined(separator: ",")
        if tab == item { tab = .home; path = NavigationPath() }
    }

    private func showAllTabs() { hiddenTabsCSV = "" }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            railHeader
            ForEach(visibleTabs) { item in
                sidebarRow(item)
            }
            Spacer()
        }
        // Top row aligns with the content header's title (matching top inset).
        .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 12)
        .frame(width: railCollapsed ? 56 : 176)
        .animation(.easeInOut(duration: 0.2), value: railCollapsed)
        // Prefetch the collections so their nav badges populate without visiting each
        // tab. Guarded so it doesn't refetch what's already loaded.
        .task {
            // Concurrently, not one after another.
            //
            // These are seven independent round trips to the same server, and they ran in
            // series — so first paint waited for the sum of them, and the last badge to
            // populate waited on six requests that had nothing to do with it. None depends
            // on another's result; the sequence was just the order they were written in.
            //
            // A task group rather than `async let`: the set is heterogeneous and the ones
            // that are already loaded should contribute nothing at all.
            await withTaskGroup(of: Void.self) { group in
                if library.albums.isEmpty { group.addTask { await library.loadAlbums() } }
                if library.artists.isEmpty { group.addTask { await library.loadArtists() } }
                if library.playlists.isEmpty { group.addTask { await library.loadPlaylists() } }
                if library.starred.songs.isEmpty, library.starred.albums.isEmpty,
                   library.starred.artists.isEmpty {
                    group.addTask { await library.loadStarred() }
                }
                // Radio stations, for the Radio nav badge.
                group.addTask { await model.internetRadio.loadIfNeeded() }
                // Whether the server implements the Subsonic podcast API; the Podcasts tab
                // uses this to pick its backend (server-managed vs Baton's own RSS).
                group.addTask { await model.podcastCapability.probeIfNeeded() }
                // Client-side podcast subscriptions, for that badge.
                group.addTask { await model.podcastSubscriptions.loadIfNeeded() }
            }
            // Local, synchronous, and cheap — no reason to be in the group.
            model.podcastProgress.loadIfNeeded()
            model.pins.loadIfNeeded()
        }
    }

    @ViewBuilder
    private func sidebarRow(_ item: MusicTab) -> some View {
        let selected = tab == item
        // Selection was accent-coloured text on an accent-tinted background — two channels,
        // both colour. With Differentiate Without Color on, neither reaches the user, so
        // the current section looked exactly like the other nine.
        let marker = DifferentiateWithoutColor(isOn: differentiateWithoutColor).selectionMarker
        Button {
            tab = item
            path = NavigationPath() // leave any drill-down when switching sections
        } label: {
            Group {
                if railCollapsed {
                    // Icon only, centered; no count badge when collapsed. Tooltip names
                    // the section.
                    Image(systemName: item.icon)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(selected ? Color.accentColor : .primary)
                        .frame(maxWidth: .infinity)
                        .help(item.label)
                } else {
                    HStack(spacing: 6) {
                        if selected, let marker {
                            Image(systemName: marker)
                                .font(.caption2.weight(.bold))
                                .accessibilityHidden(true)
                        }
                        Label(item.label, systemImage: item.icon)
                            .font(.callout.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.accentColor : .primary)
                        Spacer(minLength: 4)
                        if let count = tabCount(item) {
                            Text("\(count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(
                                    Capsule().fill(selected ? Color.badgeTint() : Color.badgeIdleTint)
                                )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, railCollapsed ? 4 : 10).padding(.vertical, 7)
            .background(
                selected ? AnyShapeStyle(Color.sidebarSelectionTint()) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .animation(.easeInOut(duration: 0.18), value: selected)
        }
        .buttonStyle(.plain)
        // Which section you are in, and how much is in it.
        //
        // Selection was signalled by colour and a tinted background alone, so VoiceOver
        // read every rail row identically whether or not it was the current one — and the
        // count badge beside each label went unread entirely, which is the one number the
        // rail exists to show.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.label)
        .accessibilityValue(tabCount(item).map { "\($0)" } ?? "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        // Right-click to hide a section from the rail (still reachable via the Go menu). Home can't
        // be hidden; "Show All Sections" appears once anything is hidden.
        .contextMenu {
            if item != .home {
                Button("Hide \(item.label)", systemImage: "eye.slash") { hideTab(item) }
            }
            if !hiddenTabs.isEmpty {
                Button("Show All Sections", systemImage: "eye") { showAllTabs() }
            }
        }
    }

    /// The rail's top line: a single round **close** button (pop-out window only) and the
    /// collapse/expand chevron — both aligned with the content header's title. Expanded:
    /// close leading, chevron trailing on one line. Collapsed: stacked and centered so they
    /// line up with the icon column below.
    @ViewBuilder
    private var railHeader: some View {
        if railCollapsed {
            // Collapsed: no room for traffic lights → a single red close button (pop-out
            // only) stacked above the expand chevron, centered with the icon column.
            VStack(spacing: 8) {
                if let windowClose { closeButton(windowClose) }
                collapseChevron
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 2)
        } else {
            // Expanded: the native traffic lights show at the top-left; the rail just needs
            // the collapse chevron on the right.
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                collapseChevron
            }
            .padding(.bottom, 2)
        }
    }

    /// A red, traffic-light-style round button that closes the pop-out window (⌘W also
    /// works). Shows an ✕ on hover, like the real close control.
    private func closeButton(_ action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                Image(systemName: "xmark")
                    .font(.system(size: 7, weight: .black))
                    .foregroundStyle(.black.opacity(0.55))
                    .opacity(closeHovering ? 1 : 0)
            }
            .frame(width: 14, height: 14)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { closeHovering = $0 }
        .help("Close window (⌘W)")
    }

    /// Collapse / expand the rail (icons-only ⇄ full).
    private var collapseChevron: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { railCollapsed.toggle() }
        } label: {
            Image(systemName: railCollapsed ? "sidebar.left" : "chevron.left.2")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: railCollapsed ? nil : 30, height: 28)
                .frame(maxWidth: railCollapsed ? .infinity : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(railCollapsed ? "Expand sidebar" : "Collapse sidebar")
        .accessibilityLabel(railCollapsed ? "Expand sidebar" : "Collapse sidebar")
    }

    /// Item count for a nav badge (nil = no badge — Search has no fixed total, and a
    /// not-yet-loaded collection shows nothing rather than a misleading 0).
    private func tabCount(_ item: MusicTab) -> Int? {
        switch item {
        case .home: nil
        case .search: nil
        case .mixes: nil
        case .albums: library.albums.isEmpty ? nil : library.albums.count
        case .artists: library.artists.isEmpty ? nil : library.artists.count
        case .playlists: library.playlists.isEmpty ? nil : library.playlists.count
        case .starred:
            {
                let total = library.starred.songs.count + library.starred.albums.count + library.starred.artists.count
                return total == 0 ? nil : total
            }()
        case .history:
            model.musicHistory.recentlyPlayed.isEmpty ? nil : model.musicHistory.recentlyPlayed.count
        case .radio: model.internetRadio.stations.isEmpty ? nil : model.internetRadio.stations.count
        case .downloads:
            MusicDownloadStore.shared.downloadedIDs.isEmpty ? nil : MusicDownloadStore.shared.downloadedIDs.count
        case .podcasts:
            // On a server with native podcasts the tab shows *server* channels (not on the model),
            // so the client-subscription count would be misleading — show no badge there. Only the
            // client-side backend (what the badge can actually count) gets a badge.
            model.podcastCapability.support == .supported || model.podcastSubscriptions.channels.isEmpty
                ? nil : model.podcastSubscriptions.channels.count
        case .later:
            model.pins.pins.isEmpty ? nil : model.pins.pins.count
        case .clippings:
            // The readings; a book's chapters are counted in Books.
            { let n = BookShelf.readingCount(items: model.clippings.items); return n == 0 ? nil : n }()
        case .books:
            // A book is one entry, however many chapters it has (F3), as the list shows it.
            {
                let jobs = model.documentsSwitch.isOn ? model.documents.jobs : []
                let n = BookShelf.bookCount(items: model.clippings.items, jobs: jobs)
                return n == 0 ? nil : n
            }()
        case .addedMusic:
            model.addedMusic.items.isEmpty ? nil : model.addedMusic.items.count
        // Folders are lazy-loaded on first visit; a count here would force the fetch
        // just to draw a number nobody asked for.
        case .folders: nil
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            // A library-level error banner across every tab — now dismissible, so a transient error
            // on one fetch doesn't haunt unrelated tabs until the next reload.
            if let error = library.lastError, error != dismissedError {
                HStack(spacing: 6) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Color.warningTint)
                    Spacer(minLength: 6)
                    Button { dismissedError = error } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss")
                        .accessibilityLabel("Dismiss")
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
            tabContent
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if !library.isConfigured && !Self.worksWithoutServer(tab) {
            MusicNotConnectedView()
        } else {
            sectionContent
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch tab {
        case .home: MusicHomeView()
        case .search: MusicSearchView()
        case .mixes: MusicMixesView()
        case .albums: albumsTab
        case .artists: artistsTab
        case .playlists: playlistsTab
        case .starred: starredTab
        case .history: MusicHistoryView()
        case .later: MusicPinnedView()
        case .clippings: MusicClippingsView()
        case .books: MusicBooksView()
        case .podcasts: MusicPodcastsView()
        case .radio: MusicRadioView()
        case .downloads: MusicDownloadsView()
        case .addedMusic: MusicAddedMusicView()
        case .folders: MusicFoldersView()
        }
    }

    // MARK: - Tabs

    private var albumsTab: some View {
        VStack(spacing: 0) {
            MusicBrowseHeader(
                title: "Albums",
                count: filteredAlbums.count,
                filter: $albumSearch,
                filterPrompt: "Filter albums",
                filterFocused: $albumFilterFocused,
                filterHistoryKey: "albums",
                layout: $albumLayout,
                accessory: { albumFilterMenu },
                leading: {
                    if albumSel.isEmpty {
                        MusicMiniTransport()
                        Toggle(isOn: $hideAutoImports) { Text("Hide auto-imports") }
                            .toggleStyle(.button).controlSize(.small)
                            .help("Hide auto-imported YT/junk albums")
                        if !filteredAlbums.isEmpty {
                            selectAllButton("Select all albums (⌘A)", albumFilterFocused) { albumSel.selectAll(orderedAlbumIDs) }
                        }
                    } else {
                        albumSelectionBar
                    }
                },
                sortMenu: {
                    MusicSortControls(
                        ascending: $albumSortAscending,
                        selection: Binding(
                            get: { library.albumSort },
                            set: { newValue in
                                guard library.albumSort != newValue else { return }
                                library.albumSort = newValue
                                Task { await library.loadAlbums() }
                            }
                        )
                    )
                }
            )
            if albumLayout == .list {
                VStack(spacing: 0) {
                    BrowseColumns.header("Album", showTime: true, showRating: true, selectable: true, showGenre: true, showYear: true, showLike: true)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    Divider()
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(filteredAlbums.enumerated()), id: \.element.id) { index, album in
                                    MusicAlbumRow(
                                        album: album,
                                        isSelected: albumSel.contains(album.id),
                                        highlighted: albumKbIndex == index,
                                        onToggleSelect: { albumSel.clicked(album.id, ordered: orderedAlbumIDs) }
                                    )
                                    .id(album.id)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        // Same loading/empty treatment as the grid — the list layout previously showed a
                        // bare column header over nothing on a slow or empty fetch. (global banner owns errors)
                        .contentState(
                            ContentDisplayState.resolve(
                                isLoading: library.isLoading && library.albums.isEmpty,
                                error: nil,
                                isEmpty: filteredAlbums.isEmpty
                            ),
                            emptyTitle: albumSearch.isEmpty ? "No albums" : "No matches",
                            emptyMessage: albumSearch.isEmpty
                                ? "This library has no albums yet."
                                : "No albums match “\(albumSearch)”.",
                            emptySymbol: "square.stack",
                            onRetry: { Task { await library.loadAlbums() } }
                        )
                        // ↑/↓ move a highlighted album, Return opens it (navigates).
                        .keyboardRowNavigation(
                            highlighted: $albumKbIndex, count: filteredAlbums.count, proxy: proxy,
                            idForIndex: { filteredAlbums[$0].id },
                            onActivate: { path.append(filteredAlbums[$0]) }
                        )
                    }
                }
                .frame(maxWidth: .infinity).padding(.horizontal, 16)
            } else {
                ScrollViewReader { proxy in
                    ScrollView { albumGrid(filteredAlbums).padding(12) }
                        // Arrow keys through the grid. This is the *default* layout on
                        // Albums, and it was keyboard-dead: Tab reached it, the arrows did
                        // nothing. Column count is passed rather than measured because the
                        // grid is `.adaptive(minimum:)` — only the layout knows how many
                        // fit, and a guess would move the cursor somewhere the eye did not
                        // follow.
                        .keyboardGridNavigation(
                            highlighted: $albumKbIndex,
                            count: filteredAlbums.count,
                            columns: Self.gridColumns(forWidth: gridWidth),
                            proxy: proxy,
                            idForIndex: { filteredAlbums[$0].id },
                            onActivate: { path.append(filteredAlbums[$0]) }
                        )
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { gridWidth = $0 }
                    // The dismissible library banner owns error reporting (no double-report); the grid
                    // handles loading/empty, and suppresses "empty" during an error so it isn't
                    // mislabeled "No albums" while the banner explains the real failure.
                    .contentState(
                        ContentDisplayState.resolve(
                            isLoading: library.isLoading && library.albums.isEmpty,
                            error: nil,
                            isEmpty: filteredAlbums.isEmpty && library.lastError == nil
                        ),
                        emptyTitle: albumSearch.isEmpty ? "No albums" : "No matches",
                        emptyMessage: albumSearch.isEmpty
                            ? "This library has no albums yet."
                            : "No albums match “\(albumSearch)”.",
                        emptySymbol: "square.stack",
                        onRetry: { Task { await library.loadAlbums() } }
                    )
            }
        }
        .task { if library.albums.isEmpty { await library.loadAlbums() } }
        .onChange(of: orderedAlbumIDs) { albumSel.reconcile(orderedAlbumIDs) }
        .confirmationDialog(
            "Mark all tracks in \(selectedAlbums.count) album\(selectedAlbums.count == 1 ? "" : "s") for removal?",
            isPresented: $showAlbumRemoveConfirm, titleVisibility: .visible
        ) {
            Button("Mark All for Removal", role: .destructive) { batchAlbumRemove() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every track in the selected albums is unliked and rated 1 star, so a library-cleanup tool can remove them later.")
        }
    }

    private var artistsTab: some View {
        MusicArtistsBrowser()
    }

    private var playlistsTab: some View {
        VStack(spacing: 0) {
            MusicBrowseHeader(
                title: "Playlists",
                count: filteredPlaylists.count,
                filter: $playlistSearch,
                filterPrompt: "Filter playlists",
                filterFocused: $playlistFilterFocused,
                filterHistoryKey: "playlists",
                layout: $playlistLayout,
                accessory: { EmptyView() },
                leading: {
                    if playlistSel.isEmpty {
                        MusicMiniTransport()
                        Button { showingNewPlaylist = true } label: { Label("New Playlist", systemImage: "plus") }
                            .controlSize(.small)
                        if !filteredPlaylists.isEmpty {
                            selectAllButton("Select all playlists (⌘A)", playlistFilterFocused) { playlistSel.selectAll(orderedPlaylistIDs) }
                        }
                    } else {
                        playlistSelectionBar
                    }
                },
                sortMenu: {
                    MusicSortControls(ascending: $playlistSortAscending, selection: $playlistSort) {
                        Divider()
                        Toggle("Hide empty playlists", isOn: $hideEmptyPlaylists)
                    }
                }
            )
            Group {
                if playlistLayout == .list {
                    VStack(spacing: 0) {
                        BrowseColumns.header("Playlist", showTime: true, selectable: true)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                        Divider()
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(filteredPlaylists) { playlist in
                                    playlistListRow(playlist)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.horizontal, 16)
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                            ForEach(filteredPlaylists) { playlist in
                                playlistGridCell(playlist)
                            }
                        }
                        .padding(12)
                    }
                }
            }
            // Unified loading/empty treatment (was two hand-rolled VStacks + no loading state).
            .contentState(
                ContentDisplayState.resolve(
                    isLoading: library.isLoading && library.playlists.isEmpty,
                    error: nil,
                    isEmpty: filteredPlaylists.isEmpty
                ),
                emptyTitle: playlistSearch.isEmpty ? "No playlists yet" : "No matches",
                emptyMessage: playlistSearch.isEmpty
                    ? "Create one with “New Playlist”, or save a queue as a playlist."
                    : "No playlists match “\(playlistSearch)”.",
                emptySymbol: "music.note.list",
                onRetry: { Task { await library.loadPlaylists() } }
            )
        }
        .task { if library.playlists.isEmpty { await library.loadPlaylists() } }
        .onChange(of: orderedPlaylistIDs) { playlistSel.reconcile(orderedPlaylistIDs) }
        .confirmationDialog(
            "Delete \(selectedPlaylists.count) playlist\(selectedPlaylists.count == 1 ? "" : "s")?",
            isPresented: $showPlaylistDeleteConfirm, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { batchPlaylistDelete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently removes the selected playlists. The songs themselves aren't deleted.")
        }
        .alert("New playlist", isPresented: $showingNewPlaylist) {
            TextField("Name", text: $newPlaylistName)
            Button("Create") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                if !name.isEmpty { Task { await library.createPlaylist(name: name) } }
            }
            Button("Cancel", role: .cancel) { newPlaylistName = "" }
        }
    }

    private var starredTab: some View {
        MusicLikedView()
    }

    // MARK: - Reusable

    func albumGrid(_ albums: [NavidromeAlbum]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
            ForEach(albums) { album in
                AlbumGridCell(
                    album: album,
                    selectable: true,
                    isSelected: albumSel.contains(album.id),
                    onToggleSelect: { albumSel.clicked(album.id, ordered: orderedAlbumIDs) }
                )
            }
        }
    }

    /// A compact "Select all" affordance for a browse header (⌘A when the filter field
    /// isn't focused), shown when nothing is selected yet.
    private func selectAllButton(_ help: String, _ filterFocused: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label("Select", systemImage: "checklist").font(.caption).labelStyle(.titleAndIcon)
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .keyboardShortcut(filterFocused ? nil : KeyboardShortcut("a", modifiers: .command))
        .help(help)
    }

    // MARK: - Album batch actions (via shared MusicBatchActions)

    private func albumTracks() async -> [NavidromeSong] { await MusicBatchActions.songs(ofAlbums: selectedAlbums, model) }

    private var albumSelectionBar: some View {
        let label = "\(selectedAlbums.count) albums"
        let name = selectedAlbums.count == 1 ? (selectedAlbums.first?.name ?? label) : "\(selectedAlbums.count) Albums"
        return MusicSelectionBar(
            count: selectedAlbums.count,
            allSelected: albumSel.allSelected(orderedAlbumIDs),
            selectAllShortcut: !albumFilterFocused,
            onToggleSelectAll: { albumSel.toggleSelectAll(orderedAlbumIDs) },
            onClear: { albumSel.clear() }
        ) {
            MusicBatchButton(system: "play.fill", help: "Play selected") { MusicBatchActions.play(model, shuffle: false, label: label, kind: .album, gather: albumTracks) }
            MusicBatchButton(system: "shuffle", help: "Shuffle selected") { MusicBatchActions.play(model, shuffle: true, label: label, kind: .album, gather: albumTracks) }
            MusicBatchButton(system: "text.append", help: "Add to queue") { MusicBatchActions.queue(model, gather: albumTracks) }
            MusicBatchButton(system: "square.and.arrow.down", help: "Save as playlist") { MusicBatchActions.save(model, name: name, gather: albumTracks) }
            MusicBatchAddToPlaylistMenu(gather: albumTracks)
            MusicBatchButton(system: "arrow.down.circle", help: "Download") { MusicBatchActions.download(model, gather: albumTracks) }
            MusicBatchButton(system: "xmark.bin", help: "Mark all for removal") { showAlbumRemoveConfirm = true }
        }
    }

    private func batchAlbumRemove() { MusicBatchActions.markForRemoval(model, gather: albumTracks) { albumSel.clear() } }

    // MARK: - Playlist batch actions (via shared MusicBatchActions)

    private func playlistTracks() async -> [NavidromeSong] { await MusicBatchActions.songs(ofPlaylists: selectedPlaylists, model) }

    private var playlistSelectionBar: some View {
        let label = "\(selectedPlaylists.count) playlists"
        return MusicSelectionBar(
            count: selectedPlaylists.count,
            allSelected: playlistSel.allSelected(orderedPlaylistIDs),
            selectAllShortcut: !playlistFilterFocused,
            onToggleSelectAll: { playlistSel.toggleSelectAll(orderedPlaylistIDs) },
            onClear: { playlistSel.clear() }
        ) {
            MusicBatchButton(system: "play.fill", help: "Play selected") { MusicBatchActions.play(model, shuffle: false, label: label, kind: .playlist, gather: playlistTracks) }
            MusicBatchButton(system: "shuffle", help: "Shuffle selected") { MusicBatchActions.play(model, shuffle: true, label: label, kind: .playlist, gather: playlistTracks) }
            MusicBatchButton(system: "text.append", help: "Add to queue") { MusicBatchActions.queue(model, gather: playlistTracks) }
            MusicBatchButton(system: "arrow.down.circle", help: "Download") { MusicBatchActions.download(model, gather: playlistTracks) }
            MusicBatchButton(system: "trash", help: "Delete selected", tint: .red) { showPlaylistDeleteConfirm = true }
        }
    }

    /// Playlist deletion is not song-based — it removes the containers themselves.
    private func batchPlaylistDelete() {
        let playlists = selectedPlaylists
        guard !playlists.isEmpty else { return }
        Task {
            for playlist in playlists { await library.deletePlaylist(id: playlist.id) }
            model.music.postToast("Deleted \(playlists.count) playlist\(playlists.count == 1 ? "" : "s")", symbol: "trash")
            playlistSel.clear()
        }
    }
}

/// A hover-lifting album cell. A *single* `.onHover` here drives the card's play
/// button, the scale, and the `zIndex` lift — nesting a second `.onHover` inside
/// the card makes this outer one miss events, so the card takes hover as input.
/// `LazyVGrid` honors the `zIndex`, so the hovered card rises above its neighbors.
struct AlbumGridCell: View {
    @Environment(MusicModel.self) private var model
    let album: NavidromeAlbum
    /// Whether the multi-select checkbox is offered (off in contexts without a selection,
    /// e.g. the artist-detail albums section).
    var selectable = false
    var isSelected = false
    var onToggleSelect: () -> Void = {}
    @State private var hovering = false
    @State private var showRemoveConfirm = false

    private func run(_ body: @escaping () async -> Void) { Task { await body() } }

    var body: some View {
        NavigationLink(value: album) { MusicAlbumCard(album: album, previewHovering: hovering) }
            .buttonStyle(.plain)
            .overlay(alignment: .topLeading) {
                if selectable, hovering || isSelected {
                    MusicSelectCheckbox(isSelected: isSelected, onToggle: onToggleSelect)
                        .padding(6).shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                }
            }
            .hoverLift(hovering)
            .zIndex(hovering ? 1 : 0)
            .animation(.easeOut(duration: 0.16), value: hovering)
            .onHover { hovering = $0 }
            // Full parity with the album list row + artist card: identical right-click menu.
            .contextMenu {
                albumActionMenuItems(album, model, run: run, onRemove: { showRemoveConfirm = true })
            }
            .albumRemovalConfirm(album, isPresented: $showRemoveConfirm) {
                run { await AlbumActions.markAllForRemoval(album, model) }
            }
    }
}

/// A compact album cover card. Hover state is supplied by the enclosing
/// `AlbumGridCell` (`previewHovering`) — the card itself no longer tracks hover,
/// to avoid nested `.onHover` swallowing the cell's events.
struct MusicAlbumCard: View {
    @Environment(MusicModel.self) private var model
    let album: NavidromeAlbum
    /// Hover state, driven by the enclosing cell (or forced in snapshots).
    var previewHovering = false

    private var isHovering: Bool {
        previewHovering
    }

    private var coverURL: URL? {
        guard let coverID = album.coverArtID else { return nil }
        return model.musicLibrary.coverArtURL(id: coverID, size: 400)
    }

    /// The descriptive line to lead with. These YT imports store the video title
    /// in `artist` and a constant source ("YT Mix") in `name`, so prefer `artist`.
    private var cardTitle: String {
        let artist = (album.artist ?? "").trimmingCharacters(in: .whitespaces)
        return artist.isEmpty ? album.name : artist
    }

    private var cardSubtitle: String {
        let artist = (album.artist ?? "").trimmingCharacters(in: .whitespaces)
        var base = artist.isEmpty ? "" : album.name
        var meta: [String] = []
        if let year = album.year { meta.append(String(year)) }
        if let genre = album.genres.first ?? album.genre, !genre.isEmpty { meta.append(genre) }
        if !meta.isEmpty {
            let suffix = meta.joined(separator: " · ")
            base = base.isEmpty ? suffix : "\(base) · \(suffix)"
        }
        return base
    }

    private var trackCountText: String? {
        guard let count = album.songCount, count > 0 else { return nil }
        return "\(count) track\(count == 1 ? "" : "s")"
    }

    private var durationText: String? {
        guard let duration = album.duration, duration > 0 else { return nil }
        return Self.albumDuration(duration)
    }

    private var playState: CollectionPlayState { model.music.collectionState(AlbumActions.source(album)) }
    private var isPlayingSource: Bool { playState.isLoaded }
    private var isPlayingNow: Bool { playState == .playing }

    var body: some View {
        MusicMediaCard(
            coverURL: coverURL,
            title: cardTitle,
            subtitle: cardSubtitle,
            trailingTop: trackCountText,
            trailingBottom: durationText,
            isHovering: isHovering,
            isSelected: isPlayingSource,
            isPlaying: isPlayingNow,
            downloadStatus: DownloadStatusBadge.status(albumID: album.id, totalTracks: album.songCount),
            // Albums are starrable on the server exactly like songs; the affordance simply
            // never existed here, which is why Home's album shelves looked inert next to
            // its track shelves.
            likeBadge: AnyView(
                EntityHeartBadge(id: album.id, serverLiked: album.isLiked, visible: isHovering, size: 14)
                    .padding(6)
            ),
            onPlay: playAlbum
        )
    }

    /// Compact total-length label for an album: "1h 12m" / "47m".
    ///
    /// Was inconsistent with itself — "1h 12m" but "47 min" — and with the phone, which
    /// has always said "47m" for the same album.
    static func albumDuration(_ seconds: Int) -> String {
        PlayTime.total(seconds) ?? "\(max(0, seconds))s"
    }

    private func playAlbum() {
        Task { await AlbumActions.play(album, model, shuffle: false) }
    }
}

/// Shown when no music server is configured — gates the whole player.
struct MusicNotConnectedView: View {
    @State private var showConnect = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.house").font(.largeTitle).foregroundStyle(.secondary)
            Text("No music server connected").font(.headline)
            Text("Connect your music server, such as Navidrome or another Subsonic server, to browse and play your library.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Connect a Music Server…") { showConnect = true }
                .buttonStyle(.borderedProminent)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showConnect) { BatonConnectSheet() }
    }
}
