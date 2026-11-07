import BatonPlaybackKit
import SwiftUI

/// Long-press actions for songs, albums, artists and playlists — the phone's answer to
/// the Mac's right-click menus.
///
/// These are one modifier rather than menus written per screen because the same actions
/// have to be available everywhere a track appears (search, album, playlist, mix, shelf,
/// queue) and a menu that exists on three of six screens is worse than none: you learn to
/// long-press, then learn it sometimes does nothing.
///
/// The engine and client methods behind every item already existed and were already
/// proven on the Mac — until now the phone simply offered no way to reach them.

// A list cell can be recycled while a menu inside its sheet opens. Presenting the
// composer from that cell replaced its @State and silently cleared the note. Each
// screen/sheet owns one stable presenter above its rows; nested sheets override it.
private struct SongShareRequest: Identifiable {
    let id = UUID()
    let song: NavidromeSong
    let coverArtURL: URL?
}

private struct SongSharePresentationKey: EnvironmentKey {
    static var defaultValue: (@MainActor @Sendable (NavidromeSong) -> Void)? { nil }
}

private extension EnvironmentValues {
    var presentSongShare: (@MainActor @Sendable (NavidromeSong) -> Void)? {
        get { self[SongSharePresentationKey.self] }
        set { self[SongSharePresentationKey.self] = newValue }
    }
}

private struct SongSharePresenter: ViewModifier {
    let model: MobileModel
    @State private var request: SongShareRequest?

    func body(content: Content) -> some View {
        content
            .environment(\.presentSongShare, { song in
                // Allocate identity and freeze the song/art URL only when opening.
                request = SongShareRequest(song: song, coverArtURL: SongSharing.artworkURL(for: song) { id, size in
                    model.musicLibrary.coverArtURL(id: id, size: size)
                })
            })
            .sheet(item: $request) { request in
                ShareSongSheet(song: request.song, coverArtURL: request.coverArtURL)
            }
            .modifier(CollectionSharePresenter())
    }
}

// The album, playlist and selection composer (specs/collection-sharing.md, "The apps"), held
// above the rows for the same reason as the song's: an album's long-press menu lives in a
// recyclable cell. Riding on `songSharePresenter` so every screen that shares a song can
// share a collection without a second modifier to forget.
private struct CollectionSharePresentationKey: EnvironmentKey {
    static var defaultValue: (@MainActor @Sendable (CollectionShareDraft) -> Void)? { nil }
}

extension EnvironmentValues {
    var presentCollectionShare: (@MainActor @Sendable (CollectionShareDraft) -> Void)? {
        get { self[CollectionSharePresentationKey.self] }
        set { self[CollectionSharePresentationKey.self] = newValue }
    }
}

private struct CollectionSharePresenter: ViewModifier {
    @State private var draft: CollectionShareDraft?

    func body(content: Content) -> some View {
        content
            .environment(\.presentCollectionShare, { draft = $0 })
            .sheet(item: $draft) { ShareCollectionSheet(draft: $0) }
    }
}

extension View {
    func songSharePresenter(model: MobileModel) -> some View {
        modifier(SongSharePresenter(model: model))
    }
}

// MARK: - Songs

struct SongContextMenu: ViewModifier {
    let song: NavidromeSong
    let model: MobileModel
    @State private var showsPlaylistPicker = false
    @State private var showsDiscovery = false
    @Environment(\.presentSongShare) private var presentSongShare
    /// Ids awaiting the two-way delete question. Empty shows nothing.
    @State private var pendingClippingDelete: [String] = []

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button {
                    model.music.playNext([song])
                } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }

                Button {
                    model.music.enqueue([song])
                } label: { Label("Add to Queue", systemImage: "text.append") }

                // Local, cross-type, and works with no server — which is why it sits above
                // the demo-mode divider with Play Next and Add to Queue rather than below
                // it with the things that need one.
                PinMenuButton(item: .song(song), model: model)

                // Clock's Alarm and Timer, with this song where Clock has a ringtone
                // Local and server songs alike, so the demo has them too.
                AlarmMenuItems(choice: .song(song))

                // Everything below needs a server: rating, playlists and similarity are
                // all server-side. In demo mode they'd fail silently, so they're absent.
                //
                // The demo-mode test was the right instinct keyed to the wrong thing: it asks
                // whether the *library* has a server, when the question is whether *this row*
                // has one. Clippings are local files in an otherwise perfectly
                // normal library, so they slipped straight through it. `isLocalOnly` asks the
                // item, and is the same predicate the Mac's rows use.
                if !model.isDemoMode, !song.isLocalOnly {
                    Divider()

                    Button {
                        Task { await model.musicLibrary.toggleLike(song) }
                    } label: {
                        let liked = model.musicLibrary.isLiked(song)
                        Label(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart")
                    }

                    // A menu can't show five tappable stars, so the current rating is
                    // marked with a checkmark — the idiom this app already uses for sort
                    // order. Every row previously carried the same outline star, so the
                    // menu could tell you what the ratings *are* but never which one you
                    // had chosen, and the parent row said "Rate" whatever the song scored.
                    let rating = model.musicLibrary.rating(song)
                    Menu {
                        ForEach((1 ... 5).reversed(), id: \.self) { stars in
                            Button {
                                Task { await model.musicLibrary.setRating(song, rating: stars) }
                            } label: {
                                if stars == rating {
                                    Label(String(repeating: "★", count: stars), systemImage: "checkmark")
                                } else {
                                    Text(String(repeating: "★", count: stars))
                                }
                            }
                        }
                        if rating > 0 {
                            Divider()
                            Button {
                                Task { await model.musicLibrary.setRating(song, rating: 0) }
                            } label: { Label("Clear rating", systemImage: "star.slash") }
                        }
                    } label: {
                        // Says the current score rather than a bare "Rate", so the rating
                        // is legible without opening anything.
                        Label(rating > 0 ? "Rated \(rating)★" : "Rate",
                              systemImage: rating > 0 ? "star.fill" : "star")
                    }

                    // Where this song lives. The player and the queue were dead ends —
                    // no path from a playing track to its album or artist anywhere on
                    // the phone, while the Mac has auto-revealed the playing track for
                    // versions. Reveal is model-level because this menu can be two
                    // sheets deep (queue, inside the player).
                    Divider()
                    if song.albumID != nil {
                        Button {
                            model.revealAlbum(of: song)
                        } label: { Label("Go to Album", systemImage: "square.stack") }
                    }
                    if let artist = model.artistNamed(song.artist) {
                        Button {
                            model.revealedArtist = artist
                        } label: { Label("Go to Artist", systemImage: "music.mic") }
                    }

                    Button {
                        showsPlaylistPicker = true
                    } label: { Label("Add to Playlist…", systemImage: "music.note.list") }

                    // A link a friend outside the LAN can play, with no app and no account
                    // (docs/plan-song-sharing.md). Inside this block because it needs the server
                    // copy: demo tracks and clippings have none.
                    Button {
                        presentSongShare?(song)
                    } label: { Label(SongAction.share.sheetLabel, systemImage: SongAction.share.symbol) }
                    .disabled(presentSongShare == nil)

                    Divider()

                    Button {
                        Task { await startRadio() }
                    } label: { Label("Start Radio", systemImage: "dot.radiowaves.left.and.right") }

                    // Start Radio's outward-facing twin: the same "more like this", asked
                    // of the public catalogues instead of the library. Next to it on
                    // purpose — they are one feature with two ranges.
                    Button {
                        showsDiscovery = true
                    } label: { Label(SongAction.findMoreLikeThis.label,
                                     systemImage: SongAction.findMoreLikeThis.symbol) }

                    // A ban keeps the song in your library and playlists — it only stops
                    // radio and autoplay suggesting it, so those suggestions learn.
                    Button {
                        model.radioBans.toggle(song.id)
                        model.preferenceSync.noteLocalChange("tonebox.music.radioBans")
                    } label: {
                        let banned = model.radioBans.isBanned(song.id)
                        Label(banned ? "Allow in Radio" : "Never Play in Radio",
                              systemImage: banned ? "checkmark.circle" : "hand.raised")
                    }

                    // The library-curation signal the Mac's pipeline reads: unlike + rate 1.
                    // Destructive-styled because it's a vote to delete the file later.
                    Button(role: .destructive) {
                        Task { await model.musicLibrary.markForRemoval(song) }
                    } label: { Label("Mark for Removal", systemImage: "trash.slash") }
                }

                // Download / Remove Download / nothing, decided by the shared rule the Mac
                // reads too. This offered a bare "Download" on everything: on a track already
                // downloaded it invited a re-download and gave no way to remove one, and on a
                // clipping it offered to fetch something no server has.
                switch MusicDownloadStore.shared.offlineAction(for: song) {
                case .unavailable:
                    // A clipping is local-only, so neither download item applies — but it is
                    // still a thing you might want gone, and this menu is where you are when
                    // you want that. Without it the only route was the Clippings screen, which
                    // is a tab away from the player you are looking at.
                    //
                    // Asks the store rather than reusing `isLocalOnly`: a bundled demo track is
                    // local-only too, and offering to delete one would be offering to delete
                    // part of the app.
                    // `forSongID:`, not `item(id:)`. The player's id is the file URL and a
                    // clipping's id is its own; both are Strings, so the wrong one compiles and
                    // returns nil forever. That shipped in 1.0.9 as a menu item nobody could see.
                    if let clipping = model.clippings.item(forSongID: song.id) {
                        Button(role: .destructive) {
                            // The clipping's own id, not the song's. Everything downstream —
                            // `remove(id:)`, the ledger tombstone, the gateway digest — is keyed
                            // that way, so handing it a file URL would delete nothing at all and
                            // report success.
                            pendingClippingDelete = [clipping.id]
                        } label: { Label("Delete Clipping…", systemImage: "trash") }
                    }
                case .remove:
                    Button(role: .destructive) {
                        MusicDownloadStore.shared.delete(song.id)
                    } label: { Label("Remove Download", systemImage: "trash.slash") }
                case .download, .inProgress:
                    Button {
                        Task { _ = await MusicDownloadStore.shared.download([song]) }
                    } label: { Label("Download", systemImage: "arrow.down.circle") }
                        .disabled(MusicDownloadStore.shared.offlineAction(for: song) == .inProgress)
                }
            }
            .sheet(isPresented: $showsPlaylistPicker) {
                PlaylistPickerSheet(songIDs: [song.id], model: model)
            }
            .sheet(isPresented: $showsDiscovery) {
                MobileDiscoverySheet(song: song)
            }
            // The same dialog the Clippings list uses, in the same words: one of these
            // buttons destroys the only copy, and the wording is what says so.
            .clippingDeleteConfirmation($pendingClippingDelete, model: model)
    }

    /// Seed a radio from this track — the shared similarity endpoint, same as the Mac's
    /// "start radio from this". The seed plays first so the tap has an immediate result.
    private func startRadio() async {
        let similar = model.radioBans.filtered(await model.musicLibrary.similarSongs(seedID: song.id))
        model.music.play(RadioQueue.build(seed: song, similar: similar),
                         source: .init(label: RadioQueue.label(song.title), kind: .radio, id: song.id))
    }
}

// MARK: - Albums

struct AlbumContextMenu: ViewModifier {
    let album: NavidromeAlbum
    let model: MobileModel
    @State private var showsPlaylistPicker = false
    @State private var pickerSongIDs: [String] = []
    @Environment(\.presentCollectionShare) private var presentCollectionShare

    func body(content: Content) -> some View {
        content
            .contextMenu {
                CollectionPlayMenuItem(model: model, source: source) {
                    Task { model.music.play(await songs(), source: source) }
                }

                Button {
                    Task { model.music.playShuffled(await songs(), source: source) }
                } label: { Label("Shuffle", systemImage: "shuffle") }

                Button {
                    Task { model.music.playNext(await songs()) }
                } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }

                Button {
                    Task { model.music.enqueue(await songs()) }
                } label: { Label("Add to Queue", systemImage: "text.append") }

                PinMenuButton(item: .album(album), model: model)

                // Wake to this album, or play it when a timer ends.
                AlarmMenuItems(item: .album(album))

                if !model.isDemoMode {
                    Divider()
                    Button {
                        Task { await model.musicLibrary.toggleLike(id: album.id, currentLiked: album.isLiked, userRating: album.userRating) }
                    } label: {
                        let liked = model.musicLibrary.isLiked(id: album.id, isLiked: album.isLiked)
                        Label(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart")
                    }
                    Button {
                        Task {
                            pickerSongIDs = await songs().map(\.id)
                            showsPlaylistPicker = true
                        }
                    } label: { Label("Add to Playlist…", systemImage: "music.note.list") }

                    // One link for the whole record. Beside the song's own
                    // Share…, behind the same server test: demo albums have no server copy.
                    // The songs load in the composer, so the menu stays instant.
                    Button {
                        presentCollectionShare?(.album(id: album.id, name: album.name, artist: album.artist ?? ""))
                    } label: { Label(SongAction.share.sheetLabel, systemImage: SongAction.share.symbol) }
                    .disabled(presentCollectionShare == nil)
                }

                Button {
                    Task { _ = await MusicDownloadStore.shared.download(await songs()) }
                } label: { Label("Download", systemImage: "arrow.down.circle") }
            }
            .sheet(isPresented: $showsPlaylistPicker) {
                PlaylistPickerSheet(songIDs: pickerSongIDs, model: model)
            }
    }

    private var source: QueueSource { .init(label: album.name, kind: .album, id: album.id) }
    private func songs() async -> [NavidromeSong] { await model.musicLibrary.albumSongs(id: album.id) }
}

// MARK: - Convenience

extension View {
    func songContextMenu(_ song: NavidromeSong, model: MobileModel) -> some View {
        modifier(SongContextMenu(song: song, model: model))
    }

    func albumContextMenu(_ album: NavidromeAlbum, model: MobileModel) -> some View {
        modifier(AlbumContextMenu(album: album, model: model))
    }
}

// MARK: - Add to playlist

/// Pick a playlist to add to, or make one on the spot. Shown from every "Add to
/// Playlist…" action so the flow is identical wherever it's reached from.
struct PlaylistPickerSheet: View {
    let songIDs: [String]
    let model: MobileModel
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var isWorking = false
    @State private var status: String?

    var body: some View {
        NavigationStack {
            List {
                Section("New playlist") {
                    HStack {
                        TextField("Name", text: $newName)
                        Button("Create") { Task { await createAndAdd() } }
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
                    }
                }
                Section("Add to") {
                    if model.musicLibrary.playlists.isEmpty {
                        Text("No playlists yet").foregroundStyle(.secondary)
                    }
                    ForEach(model.musicLibrary.playlists) { playlist in
                        Button {
                            Task { await add(to: playlist) }
                        } label: {
                            HStack {
                                Label(playlist.name, systemImage: "music.note.list")
                                Spacer()
                                Text("\(playlist.songCount)").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                        .disabled(isWorking)
                    }
                }
            }
            .navigationTitle(songIDs.count == 1 ? "Add to Playlist" : "Add \(songIDs.count) Songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
            .task { await model.musicLibrary.loadPlaylists() }
            .overlay { if isWorking { ProgressView() } }
            .alert("Playlist", isPresented: Binding(get: { status != nil }, set: { if !$0 { status = nil } })) {
                Button("OK") { status = nil; dismiss() }
            } message: {
                if let status { Text(status) }
            }
        }
    }

    private func add(to playlist: NavidromePlaylist) async {
        isWorking = true
        let added = await model.musicLibrary.addToPlaylist(id: playlist.id, songIDs: songIDs)
        isWorking = false
        // Report the count the server accepted, not the count we sent — a playlist that
        // already held the track is a different outcome from a failure, and saying
        // "added" either way would be a small lie.
        status = added > 0
            ? "Added \(added) \(added == 1 ? "song" : "songs") to \(playlist.name)."
            : "Nothing was added to \(playlist.name)."
    }

    private func createAndAdd() async {
        isWorking = true
        let name = newName.trimmingCharacters(in: .whitespaces)
        let created = await model.musicLibrary.createPlaylist(name: name, songIDs: songIDs)
        isWorking = false
        status = created != nil
            ? "Created \(name) with \(songIDs.count) \(songIDs.count == 1 ? "song" : "songs")."
            : "Couldn't create that playlist."
    }
}
