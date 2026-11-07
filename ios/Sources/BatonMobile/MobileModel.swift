import BatonSubsonicKit
import BatonShareKit
import Foundation
import Observation
import OSLog
import UIKit

/// The iPhone app's composition root — a deliberately small sibling of the Mac app's
/// `MusicModel`. It wires the shared-core engine (playback, library, scrobbling) plus
/// the one iOS-only piece, the audio session. Everything substantive lives in
/// `BatonPlaybackKit`; this file only connects it.
@MainActor
@Observable
final class MobileModel {
    let music: StreamingPlaybackController
    /// Clock-style Alarm and Timer that play a chosen item.
    let alarms: MobileAlarms
    /// A steady sound or mix for a chosen time, apart from the queue.
    let soundMachine: SoundMachinePlayer
    let musicLibrary: MusicLibraryStore
    let pins: PinStore
    let scrobbles: ScrobbleService
    /// The two external scrobble destinations, exposed so Settings can set them up on
    /// the phone rather than only inheriting tokens from a Mac settings import.
    let listenBrainz: MusicScrobbler
    let lastfm: MusicLastFM
    let history: MusicPlayHistory
    let handoff: QueueHandoff
    let podcastSubscriptions: PodcastSubscriptionStore
    let podcastProgress: PodcastProgressStore
    let equalizer: MusicEqualizer
    /// What the music friend was asked, what it did, and what you thought of it.
    let friendLog = FriendFeedbackLog()
    /// What it has learned from being told it was wrong — visible and deletable in the
    /// Friend log, and appended to its prompt as evidence rather than as rules.
    let friendLearning = FriendLearningStore()
    /// The same store the chat bridges use for "remember that…", now also the home for a
    /// rating that came with words — see `FriendLearningStore.memory`.
    let friendMemory = RemoteMemoryStore()

    /// Rate an exchange, and learn from it in the same breath.
    ///
    /// One entry point so the two can never disagree: a rating recorded without the
    /// learning step would be a thumbs-down that changes nothing, which is the version of
    /// this feature that quietly wastes someone's time.
    func rateFriendExchange(_ id: UUID, _ rating: FriendExchange.Rating,
                            fault: FriendExchange.Fault? = nil, note: String? = nil) {
        friendLog.rate(id, rating, fault: fault, note: note)
        guard let exchange = friendLog.exchanges.first(where: { $0.id == id }) else { return }
        friendLearning.memory = friendMemory
        friendLearning.learn(from: exchange)
        // An approval of the same words retires an older complaint about them. Otherwise a
        // correction outlives the problem it described, and keeps shaping answers after the
        // thing it complained about has been fixed.
        friendLearning.retireIfApproved(exchange)
    }
    /// Internet radio (station list + raw-stream engine) and the local "keep this out of
    /// radio" list — both shared with the Mac.
    /// Audio Baton made and kept: readings collected from the home gateway.
    ///
    /// The *same* `ClippingStore` the Mac uses, from BatonPlaybackKit. A clipping's id is its
    /// file URL, which `MediaKind` calls `.localFile` and `resolveStreamURL` resolves directly,
    /// so it plays through the ordinary player here exactly as it does there. That is why this
    /// is not the "small bespoke surface" the card originally proposed: a second player path
    /// would have to be maintained forever for content that needs none.
    let clippings = ClippingStore()
    /// The Clippings filter's index (M8.9), kept here so leaving Clippings does not throw away the
    /// folded text. The iPhone's list searches a clipping's title, its book's title, its source
    /// and its words.
    let clippingSearch = ClippingSearch(fields: MobileModel.clippingSearchFields)
    /// Tracks kept on this iPhone only (Add Music, `specs/add-music.md`): file URLs the ordinary
    /// player plays, outside every server action. Listed under Library → On This iPhone.
    let addedMusic = AddedMusicStore()
    /// The Add Music sheet, when it is up: from Library's +, or a file opened in Baton from Files
    /// or the share sheet. Presented by `RootTabView`.
    var addMusicRequest: AddMusicRequest?
    /// Files opened in Baton while Add Music was already up, each to have its turn after it
    /// (`AddMusicRequest.offer`).
    var waitingAddMusicFiles: [URL] = []
    static let clippingSearchFields: ClippingSearch.Fields = [.title, .documentTitle, .source, .text]

    let radio = InternetRadioStore()
    let radioBans = MusicRadioBans()
    /// Albums and artists opened from search, so search has a memory.
    let searchRecents = SearchRecents()
    /// Carries the settings that are yours rather than this device's between your devices,
    /// through the gateway. Does nothing when no gateway is configured.
    let preferenceSync = PreferenceSync(deviceName: UIDevice.current.name)
    /// Retained so the audio-mix closure keeps a strong reference to the tap processor.
    @ObservationIgnored private let eqProcessor: AudioEQProcessor
    /// Where the music friend's brain lives, and whether it has been proven to work.
    /// Observable because the Friend tab appears and disappears with it.
    let agentConfig = AgentConfig()
    /// Books made on the home server, remembered and collected the same way as on the Mac
    /// (`Shared/HomeServerBooks.swift`, M5.3). Lazy: the gateway closure reads `agentConfig`.
    /// "Chapter 1 is ready" is said from inside its collection, whichever path collects.
    @ObservationIgnored private(set) lazy var books: HomeServerBooks = {
        let books = HomeServerBooks(directory: BatonStorage.supportSubdirectory("Books"), clippings: clippings,
                                    gateway: { [weak self] in self?.gatewayBookClient() }, log: documentsLog)
        books.firstChapterArrived = MobileDocuments.chapterReadyAnnouncer()
        // A book's first send names this install, so the Baton server can push "Chapter 1 is
        // ready" to it (specs/book-ready-push.md).
        books.notifyDevice = { BookPushRegistration.shared.deviceID }
        covers.attach(to: books, clippings: clippings)
        return books
    }()
    /// Each book's cover, kept here and settled with the Baton server, the same code
    /// as the Mac's (`Shared/BookCovers.swift`).
    @ObservationIgnored private(set) lazy var covers: BookCovers = {
        let covers = BookCovers(directory: BatonStorage.supportSubdirectory("Books").appendingPathComponent("covers", isDirectory: true),
                                gateway: { [weak self] in self?.gatewayBookClient() })
        covers.playerArtwork = { [weak self] url, ids in self?.music.setArtwork(url, forSongIDs: ids) }
        return covers
    }()
    /// `baton.documents.enabled`, read live: Clippings shows or hides books and the
    /// import menu the moment the Settings switch moves, with no relaunch.
    let documentsSwitch = DefaultsSwitch(key: MobileDocuments.enabledKey, defaultValue: true)
    /// A file or link waiting for the import screen (Files "Open in", a pasted link, M5.2).
    /// Set through `offerImport(_:)` it is kept on disk until the screen closes.
    var pendingDocumentImport: URL? {
        didSet {
            if pendingDocumentImport != oldValue { importGeneration += 1 }
            if pendingDocumentImport == nil { PendingImportStore.shared.clear() }
            ImportLifecycleTrace.record(pendingDocumentImport == nil ? .pendingCleared : .pendingChanged,
                                        generation: importGeneration)
        }
    }

    /// Which offer of a document the import screen on show belongs to. It moves
    /// whenever the pending document changes, Cancel and a new document included.
    @ObservationIgnored private(set) var importGeneration = 0

    /// Ends the import an import screen was showing, and only that one.
    ///
    /// Make Audiobook's upload keeps going after Cancel, or after another document takes the
    /// screen, and calls the screen's close when it returns. That late call used to clear
    /// whatever was pending by then, closing the next document's import screen under the person.
    func endImport(generation: Int) {
        guard generation == importGeneration else {
            ImportLifecycleTrace.record(.completionIgnored, generation: generation)
            return
        }
        ImportLifecycleTrace.record(.completionAccepted, generation: generation)
        pendingDocumentImport = nil
    }

    /// The import screen's Make Audiobook, for a tapped book push: which
    /// screen pressed it, for which job, and whether the Baton server has answered.
    @ObservationIgnored private var importSend: (generation: Int, jobID: String, answered: Bool)?

    /// Make Audiobook was pressed on the import screen of `generation`, sending job `jobID`.
    func importSending(generation: Int, jobID: String) {
        guard generation == importGeneration else { return }
        importSend = (generation, jobID, false)
    }

    /// The Baton server has the import screen's book. Its document is no longer kept for a
    /// relaunch: the book is made, so offering the document again would only ask for it twice.
    func importSent(generation: Int) {
        guard generation == importGeneration, importSend?.generation == generation else { return }
        importSend?.answered = true
        PendingImportStore.shared.clear()
    }

    /// The import screen as a tapped book push sees it.
    var importScreenForPush: BookPushTap.ImportScreen {
        guard pendingDocumentImport != nil else { return .none }
        guard let send = importSend, send.generation == importGeneration else { return .unsent }
        return .sent(jobID: send.jobID, answered: send.answered)
    }

    /// Asks the Library tab to show Books, and the book when it is known.
    /// `RootTabView` switches to the tab and `LibraryView` opens the screens, then clears it.
    var booksReveal: BooksReveal?

    struct BooksReveal: Equatable {
        var documentID: String?
        var id = UUID()
    }

    /// A tapped "Chapter 1 is ready" (`BookPushTap`).
    func openBookPush(reference: String) {
        guard documentsSwitch.isOn else { return }
        let tap = BookPushTap.decide(reference: reference, deviceID: BookPushRegistration.shared.deviceID,
                                     books: books.records.map { (jobID: $0.jobID, documentID: $0.documentID) },
                                     shelf: Set(shelfBooks.map(\.documentID)), importScreen: importScreenForPush)
        if tap.closesImport { pendingDocumentImport = nil }
        booksReveal = BooksReveal(documentID: tap.documentID)
    }

    /// Offer a document from outside the app (the share sheet, Files, a picked file, a pasted
    /// link) to the import screen, kept on disk so a force-quit before the screen closes does
    /// not lose it: a shared file has already left the share inbox by now.
    func offerImport(_ url: URL) {
        ImportLifecycleTrace.record(.offered, generation: importGeneration)
        // A Baton share link is not a page to read, and its fragment is the song's key: kept as
        // one it was written to disk, named a document after itself and sent to the gateway by
        // Send to my Mac. Any other page is kept without its fragment.
        if !url.isFileURL {
            guard !PendingShareInbox.isBatonShareLink(url, shareServer: SongSharing.configuredServer()) else {
                linkFailure = Self.shareLinkIsNotADocument
                return
            }
            pendingDocumentImport = PendingImportStore.shared.keep(PendingShareInbox.withoutFragment(url))
            return
        }
        pendingDocumentImport = PendingImportStore.shared.keep(url)
    }

    static let shareLinkIsNotADocument = "That is a Baton song link. Open it from Messages or Safari to play it."
    /// This phone's book storage: rules, Keep, Remove Download, Recently removed and the weekly
    /// suggestion (M6.3 to M6.5), the same code as the Mac's.
    @ObservationIgnored private(set) lazy var bookCleanup: BookCleanup = {
        let cleanup = BookCleanup(directory: BatonStorage.supportSubdirectory("Books"), clippings: clippings,
                                  homeServer: books, log: documentsLog)
        cleanup.dropFromQueue = { [weak self] ids in self?.music.dropFromQueue(ids: Set(ids)) }
        // A deleted book gone for good takes its cover with it.
        cleanup.purged = { [weak self] documentID in self?.covers.forgetIfGone(documentID: documentID) }
        return cleanup
    }()
    @ObservationIgnored private(set) lazy var agent: AgentClient = {
        let client = AgentClient(tools: AgentTools(model: self), player: music, config: agentConfig)
        // The loop was open here: corrections were being written and never sent, so the
        // Friend log's promise that they were "added to what the friend is told about you"
        // was false on the phone. Read fresh on every question, not captured once, or a
        // rating would not take effect until the next launch.
        client.learnedCorrections = { [weak self] in
            guard let self else { return nil }
            // Two sources, one block: what they have told the friend they mean (memory),
            // and what it demonstrably got wrong (corrections). Memory first — guidance
            // before evidence.
            return [friendMemory.rendered(), friendLearning.promptBlock]
                .compactMap { $0 }
                .joined(separator: "\n\n")
                .nilIfEmpty
        }
        return client
    }()
    @ObservationIgnored private(set) lazy var voice: VoiceInput = VoiceInput(controller: music)
    /// Makes this phone the gateway's player while Baton is foregrounded.
    @ObservationIgnored private(set) lazy var deviceLink: GatewayDeviceLink =
        GatewayDeviceLink(tools: AgentTools(model: self), config: agentConfig)

    @ObservationIgnored private let audioSession: MobileAudioSession

    // MARK: - Experimental audio engine (docs/audio-engine-ios.md)

    /// Opt-in AVAudioEngine deck for library streams, mirroring the Mac's setting. It is
    /// what makes the equalizer and the live now-playing bars work on *streamed* audio:
    /// the tap-based path they use today (`MTAudioProcessingTap`) never runs for an
    /// HTTP-streamed AVPlayer item, so on this phone the ten-band equalizer in Settings
    /// has only ever affected downloads. Podcasts, downloads and radio stay on AVPlayer.
    static let experimentalEngineKey = "baton.music.experimentalEngine"
    @ObservationIgnored private(set) var engineBridge: EngineDeckBridge?

    /// True once a server is configured — gates the onboarding flow.
    var isConfigured: Bool { NavidromeConfig.isConfigured }

    /// True while the app is running on the bundled demo library instead of a server.
    /// Screens read it to explain themselves ("this is the demo") and to hide the
    /// handful of actions that need a server to mean anything.
    var isDemoMode = false

    /// What the app is showing. Replaces a `showsSetup` boolean that had grown two
    /// companions (`isDemoMode`, `credentialsRejected`) which could contradict each other —
    /// "in demo mode *and* showing setup" was representable and meaningless.
    ///
    /// It lives here rather than in the `App` struct so that disconnecting brings setup
    /// back; as `@State` evaluated once at launch it left a disconnected app empty and
    /// unrecoverable until the next cold start.
    enum Phase: Equatable {
        case loading
        case needsSetup
        case demo
        case ready
    }

    var phase: Phase = .loading

    /// Kept as the single question the setup gate asks, so call sites read as intent
    /// ("do we need setup?") rather than as enum plumbing.
    var showsSetup: Bool {
        get { phase == .needsSetup }
        set { phase = newValue ? .needsSetup : (isDemoMode ? .demo : .ready) }
    }

    /// True only when the server actively rejected the stored credentials. Distinct from
    /// "offline": the setup screen says something different, and being wrong about which
    /// one it is costs someone either their config or an accurate explanation.
    ///
    /// Read by `OnboardingView` so a re-authentication doesn't look like a first run.
    var credentialsRejected = false

    // MARK: - Reveal (Go to Album / Go to Artist)

    /// Set by any context menu that wants to open an album or artist from wherever it is
    /// — a search result, the queue, the full player. `RootTabView` presents the target
    /// as a sheet, because the asker may be nowhere near a NavigationStack it owns: the
    /// player is itself a sheet, and a context menu inside the Up Next sheet is two
    /// presentations deep. One presenter, at the root, works from everywhere.
    var revealedAlbum: NavidromeAlbum?
    var revealedArtist: NavidromeArtist?

    /// Bumped when something outside the view tree asks for the full player — today the
    /// `baton://player` deep link the Now Playing widget uses.
    ///
    /// A counter rather than a `Bool`: the widget is most often tapped when the player is
    /// already the thing you want back, and a flag that is already `true` publishes no
    /// change, so the second tap would do nothing. `RootTabView` presents on any change.
    private(set) var playerPresentationRequests = 0

    func requestFullPlayer() { playerPresentationRequests += 1 }

    /// Whether the full player sheet is up, kept by `RootTabView`, so an alarm's "Keep playing,
    /// open player" closes only what is over it rather than the player itself.
    @ObservationIgnored var fullPlayerIsUp = false

    /// Why the last `baton://` link could not be carried out, or nil. `RootTabView` shows it
    /// and clears it. See `DeepLinkOutcome`.
    var incomingShareAudioSession: IncomingShareAudioSession {
        IncomingShareAudioSession { [weak self] callback in
            guard let self else { throw ShareReceiverClient.Failure.unavailable }
            return try self.audioSession.activateForReceivedPlayback(callback)
        }
    }
    var incomingShareSceneID: UUID?
    private(set) var incomingShareGeneration = UUID()
    var incomingShare: ShareInvitation? {
        didSet {
            incomingShareGeneration = UUID()
            if incomingShare == nil { incomingShareSceneID = nil }
        }
    }
    var linkFailure: String?

    /// A song's album, built from what the song already carries. `albumID` is on every
    /// Subsonic song; the rest is cosmetic and the detail screen fetches the real thing.
    func revealAlbum(of song: NavidromeSong) {
        guard let albumID = song.albumID else { return }
        revealedAlbum = NavidromeAlbum(
            id: albumID, name: song.album ?? "Album",
            artist: song.artist, coverArtID: song.coverArtID
        )
    }

    /// The artist, when the library knows one by this song's artist name. Songs carry
    /// only the artist's *name*, so this is a lookup rather than a construction — and the
    /// menu entry simply doesn't appear when the lookup fails, which beats a button that
    /// opens an empty screen.
    func artistNamed(_ name: String?) -> NavidromeArtist? {
        guard let name, !name.isEmpty else { return nil }
        return musicLibrary.artists.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// A demo session has to outlive a relaunch: nothing is persisted server-side,
    /// so without this the demo user is dropped back at the connect wall.
    private static let demoModeKey = "baton.demoMode"

    /// Whether this launch should open into the demo library.
    ///
    /// Checks the environment override before the stored value, and deliberately at the
    /// point of use rather than seeded into `UserDefaults` early: `SessionPurge.wipeStores()`
    /// removes `demoModeKey` on `-baton.resetSession` (`baton.demoMode` is account data), and
    /// `-baton.resetSession -baton.demoMode YES` is the single most common pair across the UI
    /// suite. Seeding this key before `wipeStores()` runs would just have the reset erase it
    /// again; reading the override here, after the reset has already happened, is what
    /// An internal task `-baton.review.*` env vars and this file's `resetArgument` above already do
    /// for the same reason — was a bare `-baton.demoMode YES` launch argument.
    private static var wantsDemoMode: Bool {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["baton.demoMode"] { return raw == "YES" }
        #endif
        return BatonStorage.defaults.bool(forKey: demoModeKey)
    }

    /// Wipes the session before anything reads it.
    ///
    /// UI tests share one simulator, and one of them signs in to a real server to prove the
    /// connection badge works. Without this, every test after it inherited that connection:
    /// the demo library was gone, so "Home never opened" and four other screens failed for
    /// a reason that had nothing to do with them. State that leaks between tests turns one
    /// deliberate action into five mystery failures.
    ///
    /// DEBUG-only, and driven by a launch environment key no shipping build passes.
    ///
    /// Was a bare `-baton.resetSession` launch argument. An internal task:
    /// `XCUIApplication.launchArguments` drops a whole `-key value` group about one launch
    /// in four, so every UI test now sets this through `app.launchEnvironment` instead, read
    /// here via `ProcessInfo.processInfo.environment`.
    static let resetArgument = "baton.resetSession"

    /// Puts one real clipping in the store at launch, so a UI test can long-press one.
    ///
    /// Needed because the interesting assertions about clippings are *positive* — "this menu
    /// offers Delete Clipping…" — and a test with no clipping in it can only assert absence,
    /// which passes just as happily when the feature is broken. Two releases shipped a menu
    /// item nobody could see while a test asserting absence stayed green.
    ///
    /// DEBUG-only and driven by a launch environment key no shipping build passes, like the
    /// reset above.
    static let seedClippingArgument = "baton.seedClipping"
    /// DEBUG only: a plain-text document, handed in by a UI test as the words themselves, so the
    /// import screen can be walked offline (`DocumentImportUITests`). Environment, never a
    /// launch argument.
    static let importTextArgument = "uitestImportText"

    init() {
        #if DEBUG
        if ProcessInfo.processInfo.environment[Self.resetArgument] != nil {
            SessionPurge.wipeStores()
            // Device-local, so sign-out keeps it, but a UI test starts from the first default
            // (Pink noise, an hour), not from the last test's sounds.
            BatonStorage.defaults.removeObject(forKey: SoundMachineStore.storageKey)
            // And without the last test's own sounds.
            BatonStorage.defaults.removeObject(forKey: SoundMachineStore.customStorageKey)
            try? FileManager.default.removeItem(at: SoundMachineStore.defaultCustomDirectory)
        }
        #endif
        let controller = StreamingPlaybackController()
        music = controller
        alarms = MobileAlarms(player: controller)
        soundMachine = SoundMachinePlayer(store: SoundMachineStore(customDirectory: SoundMachineStore.defaultCustomDirectory))
        musicLibrary = MusicLibraryStore()
        pins = PinStore()
        history = MusicPlayHistory()
        // Held as properties, not inline arguments: Settings needs to configure them
        // (ListenBrainz token, Last.fm auth) and the service keeps its destinations
        // private by design.
        let listenBrainz = MusicScrobbler()
        let lastfm = MusicLastFM()
        self.listenBrainz = listenBrainz
        self.lastfm = lastfm
        // `localArchive:` is what makes the private listening archive count listens rather
        // than starts. It used to be recorded from `onTrackStarted`, so a track skipped
        // after two seconds was a play, and the phone's top tracks were a ranking of skips
        // shown next to the Mac's real numbers. Same rule on both apps now: the scrobble
        // threshold, via `ScrobbleService.completed`.
        scrobbles = ScrobbleService(listenBrainz: listenBrainz, lastfm: lastfm, localArchive: history)
        podcastSubscriptions = PodcastSubscriptionStore()
        let episodeProgress = PodcastProgressStore()
        podcastProgress = episodeProgress
        // Server-side podcast episodes carry opaque Subsonic ids, so the id-only default
        // cannot spot them; the phone has to consult the registry too or episodes scrobble
        // to Last.fm and ListenBrainz as music. The Mac has done this since the hook
        // existed; the phone never set it at all.
        scrobbles.isPodcast = { song in
            song.isPodcastEpisode || episodeProgress.isServerEpisode(song.id)
        }
        equalizer = MusicEqualizer()
        eqProcessor = AudioEQProcessor(coefficients: equalizer.coefficients, levels: AudioLevelMonitor.shared.snapshot)
        handoff = QueueHandoff(controller: controller)
        audioSession = MobileAudioSession(controller: controller)
        audioSession.configure()
        installExperimentalEngineIfEnabled()

        // Podcasts resume where the episode left off and book chapters at the synced position;
        // the hooks are installed below, once `self` is whole (`installPlaybackProgressHooks`).
        podcastProgress.loadIfNeeded()

        // Downloads survive suspension: install the background engine and re-attach
        // to any tasks that outlived the last launch.
        let engine = BackgroundDownloadEngine()
        MusicDownloadStore.shared.backgroundEngine = engine
        engine.restoreOutstandingTasks()

        // Stamp any synced setting the moment it changes, so a foreground sync has
        // something to push. Manual instrumentation had covered 3 of 16 keys.
        if !Self.isPreferenceSyncSwitchedOff() { preferenceSync.startObservingChanges() }
        // Before the first sync, so this device's existing clippings are in the first merge.
        clippings.seedLedgerIfNeeded()
        // Podcast progress, and a book's position and finished mark in the shared ledger.
        installPlaybackProgressHooks()
        // And the push that carries them to the other device when listening halts.
        installBookLedgerPush()

        // A document handed over before the app was quit is offered again. After the
        // DEBUG reset above, which forgets it, and before a UI test's own document below.
        if MobileDocuments.isEnabled(), let kept = PendingImportStore.shared.restore() {
            pendingDocumentImport = kept
            ImportLifecycleTrace.record(.restored, generation: importGeneration)
        } else if !MobileDocuments.isEnabled() {
            // Documents off: not offered, but still not kept past its age.
            PendingImportStore.shared.dropIfExpired()
        }

        #if DEBUG
        if ProcessInfo.processInfo.environment[Self.seedClippingArgument] != nil {
            seedClippingForUITests()
        }
        // The live book walk (`DocumentImportLiveWalkUITests`, `ios/scripts/books-live-walk.sh`):
        // a real home server the runner names, and a real file staged on the host (a simulator app
        // reads host paths), so the import screen opens on it with the home server answering.
        // Here in `init`, like the offline walk below: `restoreSession` is not the place, since
        // demo mode and a configured server leave it early.
        let launch = ProcessInfo.processInfo.environment
        if let url = launch["uitestGatewayURL"], let token = launch["uitestGatewayToken"], !url.isEmpty, !token.isEmpty {
            agentConfig.gatewayURL = url
            agentConfig.gatewayToken = token
        }
        // A hosted music friend model with a key, for the recap's cloud consent question
        // The key is a stand-in: the test never lets the phone reach that host.
        if let key = launch["uitestAgentAPIKey"], !key.isEmpty { agentConfig.apiKey = key }
        if let file = launch["uitestImportFile"], FileManager.default.fileExists(atPath: file) {
            pendingDocumentImport = URL(fileURLWithPath: file)
        }
        // A UI test walks the import screen offline: the document's words handed over in the
        // environment, written to a file the screen reads like any other. Documents are on by
        // default, so nothing here has to turn the flag on.
        if let text = ProcessInfo.processInfo.environment[Self.importTextArgument], !text.isEmpty {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("uitest-import-\(UUID().uuidString.prefix(8)).txt")
            if (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil {
                pendingDocumentImport = file
            }
        }
        if let raw = launch[Self.bookPositionArgument] { seedBookPositionForUITests(raw) }
        #endif

        // Last.fm authorizes in a browser; the shared engine stays platform-neutral and
        // lets the host open the URL.
        MusicLastFM.openExternalURL = { url in
            Task { @MainActor in UIApplication.shared.open(url) }
        }

        // Keep the paired watch configured (encrypted WatchConnectivity context).
        WatchConfigSync.shared.activateAndPush()

        // EQ: attach the audio-mix tap on each loaded item, same wiring as the Mac.
        let eq = equalizer
        let processor = eqProcessor
        // Attaches when the equalizer wants it *or* the now-playing bars do — gating on
        // the EQ alone left the level meter dead for everyone who never opened it.
        music.configureAudioMix = { item in
            guard eq.isEnabled || AudioLevelMonitor.shared.isEnabled else { item.audioMix = nil; return }
            Task { @MainActor in
                if let track = try? await item.asset.loadTracks(withMediaType: .audio).first {
                    item.audioMix = processor.makeAudioMix(for: track)
                }
            }
        }
        eq.onToggle = { [weak self] in self?.music.refreshAudioMix() }

        // The session must be live before the first buffer plays; the engine's
        // track-start hook is the natural activation point.
        let session = audioSession
        let library = musicLibrary
        controller.onTrackStarted = { [weak self] song in
            session.activateForPlayback()
            if self?.isDemoMode != true { self?.scrobbles.nowPlaying(song) }
            WidgetBridge.publish(
                song: song, isPlaying: true,
                artworkURL: song.artworkURL ?? library.coverArtURL(id: song.coverArtID ?? song.id, size: 300),
                elapsed: 0, duration: Double(song.duration ?? 0)
            )
        }
        controller.onScrobbleEligible = { [weak self] song, startedAt in
            guard self?.isDemoMode != true else { return }
            self?.scrobbles.completed(song, startedAt: startedAt)
        }
        // Autoplay/radio: extend the queue from server similarity, as on the Mac.
        // In demo mode there is no server to ask, and the whole library is already
        // in the queue, so autoplay stops at the end rather than hanging on a call.
        // Banned tracks are filtered here so both autoplay and Related honour them.
        // Lock screen / CarPlay like + dislike. Both actions have existed in the app for
        // versions and neither reached the one surface where you would use them without
        // looking: a phone in a pocket, a car, a watch face.
        controller.remoteLikeHandler = { [weak self] in
            guard let self, let song = music.nowPlaying else { return }
            Task { await musicLibrary.toggleLike(song) }
        }
        controller.remoteBanHandler = { [weak self] in
            guard let self, let song = music.nowPlaying else { return }
            radioBans.toggle(song.id)
            preferenceSync.noteLocalChange("tonebox.music.radioBans")
        }
        controller.remoteIsLiked = { [weak self] song in
            self?.musicLibrary.isLiked(song) ?? false
        }

        controller.relatedProvider = { [weak self] song in
            guard let self, !isDemoMode else { return [] }
            return radioBans.filtered(await musicLibrary.similarSongs(seedID: song.id))
        }

        // A station ducks the library player rather than fighting it for the output — and
        // gives that output back the moment a library track starts. Both halves live in
        // `bind(to:)`, because the phone used to wire only the first one and would play a
        // station and a track at the same time.
        radio.bind(to: controller)
        pins.loadIfNeeded()
    }

    /// First load after onboarding (or launch when already configured).
    func warmLibrary() async {
        await musicLibrary.loadAlbums()
    }

    /// Everything this model cached at launch, re-read after a settings import.
    ///
    /// WHY THIS EXISTS. "Set up from a Mac" — both routes, the QR pairing and the
    /// exported file — writes the Mac's settings into the same `UserDefaults` and Keychain
    /// this app reads, and `SettingsTransfer` has always carried far more than the server:
    /// the music friend's provider, model, base URL, gateway and both of its secrets, the
    /// equalizer, the radio bans, the lot. What it could not do is make anything look again.
    ///
    /// The stores above copy their values into properties in `init`, once, at launch. So an
    /// import landed correctly and changed nothing anybody could see, which reads exactly
    /// like a transfer that dropped half of what it was given. Worse for the music friend:
    /// the settings screen went on showing the launch-time values, so editing one field
    /// wrote a stale value back over what had just arrived.
    ///
    /// **This is the seam. A store that caches at init joins it here**, and the rule for
    /// whether it belongs is simple: if `SettingsTransfer` exports its key and this object
    /// reads that key in `init`, it has to be in this list or the import is a lie about it.
    ///
    /// Note what is deliberately absent: nothing here marks the music friend verified. The
    /// Mac's base URL is very often a LAN address this phone cannot reach on cellular, so
    /// "it worked from the Mac" is not evidence about this device. The settings arrive
    /// filled in and one tap from a test, which is as far as honesty goes.
    func reloadAfterSettingsImport() {
        agentConfig.reload()
        equalizer.reload()
        radioBans.reload()
        searchRecents.reload()
        // File-backed rather than UserDefaults-backed, and carried by the transfer's
        // documents section. Same staleness rule as everything above it: the
        // import replaced the file, and this object read it at launch.
        friendMemory.reload()
        friendLearning.reload()
        // Both cache their credentials from the Keychain in `init`, so without these the
        // post-import connection checks would validate the tokens this phone had BEFORE the
        // import and report the answer with a straight face.
        listenBrainz.reload()
        lastfm.reload()
        musicLibrary.refreshConnection()
        // The device link fixed its gateway address when it started, so without a restart it
        // went on polling the old host with the imported token. And on a
        // fresh phone it never started, because there was no gateway until now: start it here
        // rather than at the next foreground. The import runs on screen, so
        // this is the foreground the scene phase would have started it in.
        deviceLink.stop()
        if UIApplication.shared.applicationState != .background { deviceLink.start() }
    }

    #if DEBUG
    /// "1:15" stands in for a position synced from the Mac: every book this phone
    /// knows is put at chapter 2, 15 seconds, in the shared ledger, which is exactly where a
    /// `PreferenceSync` merge puts it. Environment, never launch arguments. An optional
    /// third field dates the position that many hours ago ("1:15:48"), for "Previously…".
    static let bookPositionArgument = "uitestBookPosition"

    private func seedBookPositionForUITests(_ raw: String) {
        let parts = raw.split(separator: ":")
        guard parts.count == 2 || parts.count == 3, let chapter = Int(parts[0]), let seconds = Double(parts[1]) else { return }
        let at = Date(timeIntervalSinceNow: -3600 * (parts.count == 3 ? Double(parts[2]) ?? 0 : 0))
        let documents = Set(books.records.map(\.documentID)).union(clippings.items.compactMap(\.clipping.documentID))
        var ledger = clippings.ledger
        for documentID in documents { ledger.setPosition(documentID: documentID, chapterIndex: chapter, seconds: seconds, at: at) }
        clippings.ledger = ledger
    }

    /// Copies a bundled demo track into the clipping store, so the app has a real clipping to
    /// long-press. Copied to a temporary file first because `adopt` moves what it is given, and
    /// moving a file out of the app bundle would break the demo library for the rest of the run.
    private func seedClippingForUITests() {
        guard clippings.items.isEmpty,
              let bundled = Bundle.main.url(forResource: "demo-1", withExtension: "m4a")
        else { return }
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("seeded-clipping-\(UUID().uuidString).m4a")
        do {
            try FileManager.default.copyItem(at: bundled, to: staged)
            try clippings.adopt(staged, title: "Deploy products", sourceName: "Ghostty")
        } catch {
            clippingsLog.error("could not seed a clipping: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    /// Delete clippings on every device, and report how many the gateway kept.
    ///
    /// On the model rather than in a view because more than one surface offers this now — the
    /// Clippings list and the player's long-press menu — and a delete that means "everywhere"
    /// on one screen and something subtly different on another is the worst kind of drift.
    ///
    /// `everywhere: true` writes the tombstone into the shared ledger, which is what actually
    /// reaches the Mac. The gateway delete stops a device that has never seen the
    /// file collecting it afresh, but the ledger is the durable half: an unreachable gateway
    /// still leaves a statement every device honours later. Hence the return value — the
    /// caller can say the gateway kept a copy without implying nothing was deleted.
    @discardableResult
    func deleteClippingsEverywhere(_ ids: [String]) async -> Int {
        let digests = ids.compactMap { clippings.item(id: $0)?.clipping.sha256 }
        for id in ids { clippings.remove(id: id, everywhere: true) }

        guard case let (url, token)? = bearerGateway() else { return 0 }
        let files = GatewayFiles(gatewayURL: url, token: token)

        var failed = 0
        for digest in digests {
            do { try await files.delete(id: digest) } catch {
                failed += 1
                clippingsLog.error("could not delete \(digest, privacy: .public) from the gateway: \(error.localizedDescription, privacy: .public)")
            }
        }
        return failed
    }

    /// How often to reconcile while the app is on screen. The Mac's `PreferenceSyncScheduler`
    /// uses the same interval for the same reason.
    static let syncHeartbeat: TimeInterval = 600

    @ObservationIgnored private var syncLoop: Task<Void, Never>?
    @ObservationIgnored private(set) var bookLedgerPush: BookLedgerPush?

    /// Keep reconciling while the app is on screen, not only at the moment it arrives.
    ///
    /// The phone synced on launch and on every foreground transition, and nothing else. The Mac
    /// has had a heartbeat since `PreferenceSyncScheduler` was written, for a reason recorded in
    /// its own doc comment: a feature that only fires on a trigger nobody happens to pull is
    /// indistinguishable from a broken one.
    ///
    /// It bites exactly where it was reported. Leave Baton open on the phone — which
    /// is what you do while a clipping plays, or while testing — rename that clipping on the Mac,
    /// and nothing arrives, because no transition happens to occur. The shared state was correct
    /// the whole time; the phone simply never asked again.
    ///
    /// `syncIfDue`'s own floor still applies, so this cannot hammer the gateway, and it is inert
    /// when none is configured.
    func startSyncHeartbeat() {
        guard syncLoop == nil else { return }
        syncLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.syncHeartbeat))
                guard !Task.isCancelled else { return }
                await self?.syncPreferences()
            }
        }
    }

    func stopSyncHeartbeat() {
        syncLoop?.cancel()
        syncLoop = nil
    }

    /// Whether the heartbeat is running. A sync that silently never fires is the whole of
    /// An internal task, and nothing else about the app looks different when it doesn't.
    var isSyncHeartbeatRunning: Bool { syncLoop != nil }

    /// Exchanges shared preferences with the gateway, if there is one.
    ///
    /// Best-effort by construction: a gateway that is down must never change how the app
    /// behaves, so a failure here is logged and forgotten.
    /// A test or probe instance must not take part in the owner's shared settings: its reset
    /// state would travel as the newest word (it did, on 2026-10-14, emptying the shared agent
    /// settings and replacing the gateway address with a loopback relay). The Mac's probes use
    /// the same switch (`PreferenceSyncScheduler.isSwitchedOff`). DEBUG only.
    static func isPreferenceSyncSwitchedOff(by environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        #if DEBUG
        return environment["BATON_DEBUG_PREFERENCE_SYNC"] == "off"
        #else
        return false
        #endif
    }

    /// Returns whether the gateway was reached, which `BookLedgerPush` uses to know a push landed.
    @discardableResult
    func syncPreferences(force: Bool = false) async -> Bool {
        if Self.isPreferenceSyncSwitchedOff() { return false }
        guard case let (url, _)? = bearerGateway() else { return false }
        let reached: Bool
        if force {
            reached = await preferenceSync.sync(gatewayURL: url, token: agentConfig.gatewayToken)
        } else {
            reached = await preferenceSync.syncIfDue(gatewayURL: url, token: agentConfig.gatewayToken)
        }
        // A sync merges the other device's search history straight into UserDefaults, which
        // the in-memory list can't see. Without this the Mac's searches only surface after
        // the next launch, which reads as "it doesn't sync".
        searchRecents.reload()

        // Same reason as above, for clippings: the ledger lands in UserDefaults, and a rename or
        // deletion made on the Mac only takes effect once the files here follow it.
        // The deleted ids leave the queue too, and stop playing if one of them is on the
        // speakers. This is the route nobody would think to write: the delete happened on the
        // Mac, so nothing on this phone was touched.
        music.dropFromQueue(ids: Set(clippings.reconcileWithLedger().deleted))

        // And the friend: memory and corrections merge per entry in the ledger, so the merged
        // answer lands in UserDefaults and these two hold files. Without this a memory added
        // on the Mac is in the shared ledger and invisible here until the next launch, which
        // is the same shape as the two above.
        friendMemory.adoptLedger()
        friendLearning.adoptLedger()
        return reached
    }

    /// Fetches the other device's place before a book's Play: the forced sync, or nil
    /// when sync is switched off or no gateway is set up, and then Play starts at once. A phone
    /// kept on screen never comes to the front again, so without this Play started from the
    /// phone's own older place while the Mac had moved on.
    func bookPlacePull(environment: [String: String] = ProcessInfo.processInfo.environment) -> (@MainActor () async -> Bool)? {
        if Self.isPreferenceSyncSwitchedOff(by: environment) { return nil }
        guard bearerGateway() != nil else { return nil }
        return { [weak self] in await self?.syncPreferences(force: true) ?? false }
    }

    /// A book's place and finished mark go to the other device when listening halts here: on
    /// pause and stop, debounced, and at once on leaving the foreground. Before this
    /// they waited for the next foreground or the ten-minute heartbeat, which the walk
    /// measured at 8 to 10 minutes. The push is the ordinary forced sync, so
    /// `BATON_DEBUG_PREFERENCE_SYNC=off` and an unconfigured gateway still make it a no-op.
    func installBookLedgerPush(delay: Duration = BookLedgerPush.defaultDelay,
                               push: (@MainActor () async -> Bool)? = nil) {
        let ledger = clippings
        let pusher = BookLedgerPush(delay: delay, ledger: { ledger.ledger }) { [weak self] in
            if let push { return await push() }
            return await self?.syncPreferences(force: true) ?? false
        }
        bookLedgerPush = pusher
        music.onPause = { pusher.schedule() }
        music.onStop = { pusher.schedule() }
    }

    /// Leaving the foreground: push now, under a background task so iOS lets the request finish
    /// after the app has gone. The task ends when the push does, or when iOS says time is up.
    func pushBookLedgerLeavingForeground() {
        guard let pusher = bookLedgerPush else { return }
        let app = UIApplication.shared
        let assertion = BackgroundAssertion()
        assertion.id = app.beginBackgroundTask(withName: "Baton book position") {
            MainActor.assumeIsolated {
                pusher.cancel()
                assertion.end(app)
            }
        }
        Task { @MainActor in
            await pusher.flush()
            assertion.end(app)
        }
    }

    /// Point search history at the server now signed in. Entries hold Navidrome ids, so a
    /// different library's rows would open onto errors.
    func refreshSearchScope() {
        searchRecents.setServer(SearchRecents.currentServerFingerprint())
    }

    /// Decides what the app opens into: a configured server, a resumed demo, or setup.
    ///
    /// Configured means **in**, immediately — before any network call. Baton has downloads
    /// and an offline mode, so a phone with no signal must open into the library it already
    /// has rather than bounce its owner to a connect screen they can't complete. The
    /// verification happens behind that, and only an outright rejection sends them to setup;
    /// a timeout is not evidence that a password is wrong.
    func restoreSession() async {
        wireArtworkCredentialCheck()
        #if DEBUG
        // Simulator/UI-test affordance. Synthetic taps can drive buttons and rows but not
        // text fields, so there is otherwise no way to reach any screen behind "connect to
        // a server". Mirrors KeepFloat's `-uitestFreshLogin`; never compiled into release.
        //
        // Was read through `UserDefaults.standard` off a bare `-key value` launch argument
        // (NSArgumentDomain). `XCUIApplication.launchArguments` drops a whole
        // `-key value` group about one launch in four, so every UI test now sets these
        // through `app.launchEnvironment` instead:
        //
        //   app.launchEnvironment["uitestServer"] = "https://demo.navidrome.org"
        //   app.launchEnvironment["uitestUser"] = "demo"
        //   app.launchEnvironment["uitestSecret"] = "demo"
        let env = ProcessInfo.processInfo.environment
        if let url = env["uitestServer"], let user = env["uitestUser"], let secret = env["uitestSecret"] {
            NavidromeConfig.save(urlString: url, username: user, secret: secret, authMode: .tokenSalt)
        }
        // Stand in for a friend that somebody set up and tested, so the Friend tab — and
        // everything behind it — is reachable from a test.
        //
        // Without this, `FriendMemoryUITests` skipped on any simulator that had not been set
        // up by hand, which is every clean one, and a test that always skips is coverage in
        // name only. Same category as `-uitestServer` above: it stands in for something a
        // person did, and it is DEBUG-only. Whether the *verification itself* works is a
        // different claim, proved against a real stub by `FriendVerificationEvidenceTests`.
        //
        // It has to fill the configuration in as well as mark it verified. `isReady` is
        // `isConfigured && verified == fingerprint`, so `markVerified()` alone leaves the tab
        // hidden on an unconfigured device — which is what the first version of this did, and
        // the test caught it. The endpoint is deliberately unreachable: this makes the *tab*
        // appear, and nothing here should be able to talk to a real provider by accident.
        if env["uitestVerifiedAgent"] != nil {
            if !agentConfig.isConfigured {
                agentConfig.route = .direct
                agentConfig.provider = .openAICompatible
                // A deterministic test provider may answer on loopback. Keep the ordinary
                // fixture unreachable, and never accept an owner/provider URL here.
                let localBase = env["baton.agent.baseURL"].flatMap(URL.init(string:))
                if let localBase, localBase.scheme == "http",
                   ["localhost", "127.0.0.1", "::1", "[::1]"].contains(localBase.host ?? ""),
                   localBase.user == nil, localBase.password == nil {
                    agentConfig.baseURL = localBase.absoluteString
                } else {
                    agentConfig.baseURL = "http://127.0.0.1:1/v1"
                }
                agentConfig.model = "uitest"
                agentConfig.apiKey = "uitest"
            }
            agentConfig.markVerified()
        }

        // Exactly three memories, so the screen that shows them can be looked at.
        //
        // "What it remembers" is otherwise unreachable from a test: memories are written by
        // a model deciding to remember something mid-conversation, which needs a live
        // provider and a turn that happens to go that way. Without this the only way to see
        // the section was to hand-edit `remote-memory.json` inside a simulator container,
        // and a screen that can only be reached that way is one nobody checks twice
        // Same shape and the same DEBUG-only rule as `-baton.seedClipping`.
        //
        // **It replaces rather than appends, and that is the whole point.** The first version
        // seeded only when the store was empty, which made it a fixture that depended on
        // whatever the last run left behind: the test forgets a memory as its final step, so
        // it passed once and then failed on the same simulator ever after, looking for a
        // memory its own previous run had deleted. A fixture that reads prior state is not a
        // fixture. `-baton.resetSession` does not cover this, because `SessionPurge` never
        // touches the friend's stores at all — which is its own defect.
        if env["uitestSeedMemories"] != nil {
            friendMemory.forgetEverything()
            friendMemory.remember(kind: "preference", text: "No vocals while they are working",
                                  quote: "no vocals while I'm working, please")
            friendMemory.remember(kind: "fact", text: "The gothic playlists are their partner's",
                                  quote: "the gothic playlists are my partner's, not mine")
            friendMemory.remember(kind: "vocabulary", text: "\u{201C}My trance\u{201D} means the Classic Trance playlists",
                                  quote: "when I say my trance I mean the Classic Trance ones")
        }
        #endif

        if NavidromeConfig.isConfigured {
            phase = .ready
            refreshSearchScope()
            await warmLibrary()
            await verifyCredentials()
            await syncPreferences(force: true)
        } else if Self.wantsDemoMode, DemoLibrary.isAvailable {
            startDemo()
        } else {
            showsSetup = true
        }
    }

    /// A refused cover-art request asks the existing credential check to run, rather than
    /// deciding anything on its own.
    ///
    /// Cover art is usually the first thing to notice a credential has gone bad, because a
    /// grid asks for sixty of them and the browse calls behind it may still be serving from
    /// a cache. It is a poor authority though: a reverse proxy can refuse one image for
    /// reasons that have nothing to do with the account. So the artwork layer only prompts,
    /// and `verifyCredentials` pings and decides, which is the surface the app already has
    /// for this.
    func wireArtworkCredentialCheck() {
        ArtworkCache.shared.onCredentialRefused = { [weak self] in
            Task { @MainActor [weak self] in await self?.verifyCredentials() }
        }
    }

    /// Confirms the stored credentials still authenticate, in the background.
    ///
    /// The distinction this draws is the whole point: `NavidromeError.unauthorized` means
    /// the credentials are genuinely no good and setup is the only way forward, while a
    /// transport failure means the tube, a rebooting server, or hotel wifi — all of which
    /// resolve themselves, and none of which should cost someone their configuration.
    func verifyCredentials() async {
        do {
            _ = try await NavidromeConfig.makeClient().ping()
            credentialsRejected = false
        } catch let error as NavidromeError {
            if case .unauthorized = error {
                credentialsRejected = true
                showsSetup = true
            }
            // Any other NavidromeError is transport or server-side — stay put.
        } catch {
            // URLError and friends: offline. Explicitly not a reason to log out.
        }
    }

    /// Starts a demo session. Kept here rather than at the call site so every entry
    /// point (onboarding, settings, a relaunch) goes through the same switch.
    func startDemo() {
        DemoLibrary.activate(self)
        #if DEBUG
        // AlarmSheetEvidenceUITests: listens in the play history, so What to Play's Recently
        // played has rows to show. Each demo track twice, oldest first, so the list shows it once.
        // Environment only.
        if ProcessInfo.processInfo.environment["uitestSeedPlayHistory"] == "1", history.entries.isEmpty {
            let start = Date().addingTimeInterval(-3600)
            for (index, song) in (DemoLibrary.songs + DemoLibrary.songs).enumerated() {
                history.record(song, playedAt: start.addingTimeInterval(Double(index) * 300))
            }
        }
        #endif
        BatonStorage.defaults.set(true, forKey: Self.demoModeKey)
        phase = .demo
    }

    /// Ends the demo session — called when a real server is connected, so the two
    /// libraries never overlap.
    func endDemo() {
        BatonStorage.defaults.set(false, forKey: Self.demoModeKey)
        // Every sign-in path lands here, so it's the one place search history has to be
        // re-pointed at whichever server was just connected.
        refreshSearchScope()
        defer {
            // Recompute rather than trust the caller's ordering: `showsSetup = false`
            // followed by `endDemo()` used to leave `phase == .demo` on a device that was
            // now talking to a real server, because the setter read `isDemoMode` before
            // this method cleared it.
            if phase != .needsSetup { phase = isDemoMode ? .demo : .ready }
        }
        guard isDemoMode else { return }
        music.stop()
        // Demo plays are not listening history. Left in, they surface on Home's "Recently
        // Played" and in History as tracks whose artwork can no longer resolve — bundled
        // cover ids mean nothing to a real server. Observed on device before this line.
        history.clear()
        DemoLibrary.deactivate(self)
    }

    /// Disconnects and removes this account's data from the device.
    ///
    /// `keepDownloads` is the caller's decision, not this method's: switching servers and
    /// erasing your offline music are different intentions, and only one of them is
    /// irreversible. See `SessionPurge`.
    func disconnect(keepDownloads: Bool = false) {
        SessionPurge.purge(self, keepDownloads: keepDownloads)
        isDemoMode = false
        credentialsRejected = false
        showsSetup = true
    }

    // MARK: - Experimental audio engine

    /// Hand the controller a way to build the engine deck, rather than a built one.
    ///
    /// The Mac constructs its deck in the composition root. The phone cannot: an
    /// `AVAudioEngine` will not start without an active `AVAudioSession`, and activating
    /// the session at launch cuts off whatever the user is already listening to. So the
    /// deck is built at the first moment a library stream is genuinely about to play,
    /// which is the same moment activating the session is warranted anyway.
    ///
    /// A failure to build degrades to AVPlayer in silence — the same behaviour as the Mac
    /// with no output device. The experiment must never be able to cost someone playback.
    /// Turn the experiment on or off while the app is running, on the track already
    /// playing.
    ///
    /// This is what the Settings copy promises, and until now it was untrue: the provider
    /// was installed once in `init` and nowhere else, so flipping the switch did nothing
    /// until the next launch. Playing music therefore stayed on AVPlayer, where the tap
    /// never runs for a stream — so switching equalizer presets was silent, and the
    /// equalizer looked broken when the real fault was a switch that wasn't wired.
    func setExperimentalEngine(_ enabled: Bool) {
        if enabled {
            installExperimentalEngineIfEnabled(force: true)
        } else {
            // Order matters: clear the provider first so the reload below cannot simply
            // build a new deck, then detach — which stops the deck and drops the routing
            // flag, leaving the reload to land on AVPlayer.
            music.engineDeckProvider = nil
            music.attachEngineDeck(nil)
            engineBridge = nil
        }
        music.reloadCurrentTrackForDeckChange()
    }

    /// The Sound Machine's wiring: its engine made on the first start, the
    /// session made active first, and the alarms it gives way to. Called once the model is whole.
    func startSoundMachine() {
        let machine = soundMachine
        machine.bundledSounds = SoundMachineEngine.availableSounds(in: SoundMachineEngine.bundledAssets)
        machine.makeOutput = { [weak machine] in
            let engine = try SoundMachineEngine()
            engine.onRestart = { machine?.outputDidRestart() }
            return engine
        }
        machine.willStart = { [weak self] in self?.audioSession.activateForSoundMachine() }
        machine.importer.willPreview = { [weak self] in self?.audioSession.activateForSoundMachine() }
        let store = alarms.store
        machine.nextAlarm = { [weak store] now in
            guard let store else { return nil }
            let calendar = store.calendar()
            return store.alarms.compactMap { $0.nextFire(after: now, calendar: calendar) }.min()
        }
        machine.nextAlarmOrTimer = { [weak store] now in store?.nextDue(after: now) }
        audioSession.soundMachine = machine
        // The Lock Screen shows it while the queue is quiet, and Control Center's switch
        // follows it.
        machine.didChange = { [weak self, weak machine] in
            guard let self, let machine else { return }
            music.nowPlayingStandIn = machine.isPlaying
                ? .init(title: machine.title, subtitle: "Sound Machine", startedAt: machine.startedAt ?? Date(),
                        endsAt: machine.endsAt, stop: { [weak machine] in machine?.stop() })
                : nil
            SoundMachineControlState.publish(isPlaying: machine.isPlaying)
        }
        SoundMachineControlState.publish(isPlaying: false)
    }

    /// Siri, Shortcuts and Control Center: a sound (by its raw value) or the remembered mix, for
    /// `minutes` or the remembered duration. Returns what to say.
    func startSoundMachine(sound raw: String?, minutes: Int?) -> String {
        let machine = soundMachine
        let rule = minutes.map { SoundMachineEndRule.minutes($0) } ?? machine.store.rule
        if let raw, let sound = SoundMachineSound(rawValue: raw) {
            // A sound this build lacks starts nothing, and says so.
            guard machine.start(sound: sound, rule: rule) else {
                return machine.problem ?? sound.unavailableMessage
            }
        } else {
            machine.start(layers: machine.store.layers, rule: rule)
        }
        if let problem = machine.problem { return problem }
        return "\(machine.title), \(SoundMachinePlan.remaining(until: machine.endsAt, now: Date()))."
    }

    private func installExperimentalEngineIfEnabled(force: Bool = false) {
        guard force || BatonStorage.defaults.bool(forKey: Self.experimentalEngineKey) else { return }
        music.engineDeckProvider = { [weak self] in
            guard let self else { return nil }
            audioSession.activateForPlayback()
            guard let bridge = try? EngineDeckBridge.deviceBridge() else { return nil }
            engineBridge = bridge
            bridge.startMetering(into: AudioLevelMonitor.shared.snapshot)
            pushEQToEngineAndKeepWatching()
            return bridge
        }
        audioSession.onMediaServicesReset = { [weak self] in self?.rebuildEngineAfterReset() }
    }

    /// Keep the engine deck's EQ in lockstep with `MusicEqualizer` — same mechanism as the
    /// Mac. The tap path publishes coefficients the render tap pulls; the engine's EQ is an
    /// `AVAudioUnitEQ` that wants bands pushed, and observation tracking re-pushes on every
    /// edit. This is also what makes the toggle live with no stream reload.
    private func pushEQToEngineAndKeepWatching() {
        guard let bridge = engineBridge else { return }
        let apply = { [equalizer] in
            bridge.applyEQ(bands: equalizer.bands, enabled: equalizer.isEnabled)
        }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.pushEQToEngineAndKeepWatching() }
        }
    }

    /// The audio server died: every CoreAudio object we hold is a dead handle. Detach the
    /// corpse and re-arm the provider so the next track builds a fresh engine.
    ///
    /// Rebuilding eagerly here would be wrong twice over — the session is inactive, and
    /// doing it while the user is not playing anything would activate the session behind
    /// their back. Re-arming defers the rebuild to the next real play, which is the same
    /// rule the cold-launch path follows.
    private func rebuildEngineAfterReset() {
        music.attachEngineDeck(nil)
        engineBridge = nil
        installExperimentalEngineIfEnabled()
    }
}

// MARK: - Document clippings (M5.2 to M5.4)

extension MobileModel {
    /// The gateway's book routes as Settings configures them: the same address and token kept
    /// readings travel through. Nil until both are set.
    func gatewayBookClient() -> GatewayBookClient? {
        guard case let (url, token)? = bearerGateway() else { return nil }
        return GatewayBookClient(baseURL: url, token: token)
    }

    /// The gateway Settings configures and its token, or nil until both are set, or when the
    /// address is one the token must not be sent to: plain HTTP to an IP address off the home
    /// network (`GatewayAddress.allowsBearer`). Every gateway client on the
    /// phone that carries the token starts here or at `bearerGateway(address:token:)`: the book
    /// client, Send to my Mac, kept readings, preference sync and the place pull before Play, and
    /// recaps and the dialogue cast (`MobileRecap.liveRouting`). The device link and the agent
    /// route check the same rule on their own profile (`GatewayDeviceLink.start`,
    /// `AgentClient.guardTransport`).
    func bearerGateway() -> (url: URL, token: String)? {
        Self.bearerGateway(address: agentConfig.gatewayURL, token: agentConfig.gatewayToken)
    }

    nonisolated static func bearerGateway(address: String, token: String) -> (url: URL, token: String)? {
        let raw = address.trimmingCharacters(in: .whitespaces)
        let token = token.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, !token.isEmpty, let url = URL(string: raw), url.host != nil,
              GatewayAddress.allowsBearer(to: url, isPrivate: AgentClient.isPrivateHost) else { return nil }
        return (url, token)
    }

    /// Bring down every chapter the home server has finished. "Chapter 1 is ready" is how a book
    /// made while the phone was in a pocket announces itself (M5.4); it is said by `books` as the
    /// chapter arrives, once per book and only with the app not in front, whichever path
    /// collected it. In the foreground the row in Clippings says it instead.
    func collectBooks() async {
        guard documentsSwitch.isOn else { return }
        await books.collect()
    }
}

/// The identifier of one background task, ended exactly once.
@MainActor
private final class BackgroundAssertion {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end(_ app: UIApplication) {
        guard id != .invalid else { return }
        app.endBackgroundTask(id)
        id = .invalid
    }
}


// MARK: - Add music (specs/add-music.md)

/// One showing of the Add Music sheet, with the file it opens at when one was handed over.
struct AddMusicRequest: Identifiable, Equatable {
    let id = UUID()
    var file: URL?

    /// What a file handed over from outside does: open Add Music, or wait behind the one already
    /// there. Replacing that one would take its sheet away mid-upload, which cancels the upload;
    /// the launch sheet keeps it the same way for a document (`PendingPresentation.next(among:)`),
    /// and the share inbox leaves audio unclaimed meanwhile (`MobileDocuments.inboxClaim`).
    static func offer(_ file: URL, to current: AddMusicRequest?, waiting: inout [URL]) -> AddMusicRequest {
        guard let current else { return AddMusicRequest(file: file) }
        waiting.append(file)
        return current
    }

    /// The person closed Add Music: the next file waiting, if any, has its turn. Files opened
    /// here go first; then a song shared to Baton while the sheet was up, which the activation
    /// pickup left in the share inbox because Add Music was taken.
    static func next(after waiting: inout [URL], inbox claimShared: () -> URL? = { nil }) -> AddMusicRequest? {
        if !waiting.isEmpty { return AddMusicRequest(file: waiting.removeFirst()) }
        return claimShared().map { AddMusicRequest(file: $0) }
    }
}

extension MobileModel {
    /// The flow the sheet draws: the Baton server Settings configures (nil until it is set, and
    /// never to an address the token must not travel to), and the music server for the scan and
    /// the search after it.
    func makeLibraryImportFlow() -> LibraryImportFlow {
        LibraryImportFlow(
            store: addedMusic,
            server: { [weak self] in
                self?.bearerGateway().map { GatewayLibraryImport(gatewayURL: $0.url, token: $0.token) }
            },
            library: { [weak self] in
                guard let self, !self.isDemoMode else { return nil }
                return try? NavidromeConfig.makeClient()
            })
    }

    /// An audio file from outside (Files "Open in", the share sheet), copied first because the
    /// handed-over file is readable only for a moment.
    func offerAddMusic(_ url: URL) {
        let staged = (try? MobileDocuments.stage(url)) ?? url
        addMusicRequest = AddMusicRequest.offer(staged, to: addMusicRequest, waiting: &waitingAddMusicFiles)
    }

    /// Add Music was closed: the next file opened or shared while it was up, if any, opens it
    /// again rather than waiting for Baton's next trip to the foreground.
    func endAddMusic() {
        addMusicRequest = AddMusicRequest.next(after: &waitingAddMusicFiles,
                                               inbox: { MobileDocuments.claimSharedImport(kinds: .audio) })
    }
}
