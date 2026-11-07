import BatonSpeech
import BatonSubsonicKit
import BatonShareKit
import OSLog
import SwiftUI
import UserNotifications

/// Composition root for the services that used to start inside the main "Baton" window's
/// `.task`: the MCP server, the fast-path control socket, the chat-bridge remote control,
/// read-aloud, and preference sync. None of them need a window; they need the app. Gating
/// them on that window's `.task` meant they simply never existed whenever it was closed at
/// quit and restored closed (Baton keeps running from the menu bar), so Settings → Remote and
/// → Friend Log, which both read `RemoteControlService`, rendered empty with nothing on
/// screen to say why.
///
/// **Why an `NSApplicationDelegate` and not `BatonApp.init()`.** The obvious first attempt —
/// building everything in `init()`, gated the same way `SparkleUpdater` already is — compiles
/// but crashes on first launch: `NSApp.servicesProvider = …` (used by read-aloud) force-unwraps
/// `NSApp`, and `NSApp` is `nil` until AppKit's own launch sequence assigns it, which happens
/// *after* SwiftUI finishes constructing the `App` value. `applicationDidFinishLaunching` is
/// the documented point after that assignment and before any window is guaranteed on screen,
/// and it fires exactly once per launch regardless of whether the saved window state reopens
/// the main window or leaves it closed — which is exactly the property this needed.
///
/// `RemoteControlService` reaches the `Window("Settings")` / `Window("Music Friend")` scenes
/// through `remoteHost`, not by being read straight off this delegate in the scene builder.
/// `RemoteControlHost` says why that distinction is the whole fix.
@MainActor
final class BatonAppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    /// Where the chat remote control lives, so a view can watch it appear. See
    /// `RemoteControlHost` for why the scenes read it through this box rather than through
    /// the `remote` property below.
    let remoteHost = RemoteControlHost()

    /// Chat remote control (Telegram / Discord). Shares the MCP server's audio-focus
    /// registry and drives the same `BatonMCPToolCatalog`, so a chat message and an agent
    /// call take one code path. Dormant (no bridges run) until configured in Settings →
    /// Remote, but the object itself exists for the app's whole lifetime: Settings → Remote
    /// and → Friend Log both read it.
    var remote: RemoteControlService? { remoteHost.service }

    /// The MCP control server (Streamable HTTP on loopback). Lets agents — and Tonebox —
    /// drive playback, read now-playing/queue, and duck audio via owner-token focus.
    private var mcp: BatonMCPServer? { mcpHost.server }
    /// Same shape as `remoteHost`, for the same reason: Settings > Agents reads the server's
    /// bound port and notice live, and the server only exists after launch.
    let mcpHost = MCPServerHost()
    /// The native fast-path listener (Unix socket) for latency-critical audio ducking.
    /// Shares the MCP server's audio-focus registry so socket + MCP focus interoperate (§7).
    private var controlSocket: BatonControlSocket?
    /// Notification-center delegate for the `speak_summary` tool's "Play" action. Retained
    /// for the app's lifetime so tapping a spoken-summary notification plays the audio.
    private var speechNotifier: SpeechNotificationDelegate?
    /// Owns the floating speaking-HUD panel (Pause/Resume/Stop over any Space while a summary
    /// plays). Retained for the app's lifetime; observes `music.speech` to show/hide the panel.
    private var speakingHUD: SpeakingHUDPresenter?
    /// Speaks text captured off the screen (Services entry, and later the hotkey). Retained for
    /// the app's lifetime because it owns the in-flight synthesis task for a reading.
    private var readAloud: ReadAloudCoordinator?
    /// Pulls shared settings in on its own. Before this the Mac only ever synced when
    /// someone pressed a button in Settings, so the phone's searches, podcasts and EQ
    /// simply never arrived.
    private var syncScheduler: PreferenceSyncScheduler?

    /// Set by `BatonApp.init()` to the same instance the scene's `@State` holds. SwiftUI
    /// constructs the `@NSApplicationDelegateAdaptor`-backed delegate before `init()`'s own
    /// body runs, so this is always assigned before AppKit can call
    /// `applicationDidFinishLaunching`.
    ///
    /// It must be the scene's instance, not merely *a* `MusicModel`. Everything this delegate
    /// starts (the MCP server, the control socket, the chat bridges, Shortcuts) acts on it, so
    /// a second model means an agent's "pause" or "what's playing" reaches a player nobody is
    /// listening to. See `BatonApp.init()` and an internal task.
    var incomingShareWindow: IncomingShareWindowController?
    var music: MusicModel!

    /// Set by `BatonApp.init()` to the scene's router, for the same reason as `music`.
    var commandRouter: BatonCommandRouter!

    /// Speech hosts this Mac relied on through the old loopback default, decided in
    /// `BatonApp.init()` and checked once after launch (O3).
    var speechLoopbackCandidates: [SpeechConfig.LoopbackCandidate] = []

    /// Files from one Finder hand-over, gathered until the main actor's next turn.
    private var openedFiles: [URL] = []

    /// Asks the system to re-read Baton's Services entries. pbs caches each
    /// app's NSServices when it first sees the app, and a Sparkle update replaces the bundle in
    /// place, so after the 0.20.4 update pbs still offered only Speak and Summarize with Baton,
    /// without "Make an Audiobook with Baton", until the owner ran `pbs -update`.
    /// `NSUpdateDynamicServices()` starts that same refresh. It spawns `pbs` and measured 0.4 to
    /// 12 ms per call on this Mac, so it runs on a utility queue, off the launch path. Tests
    /// replace it to count calls.
    var updateDynamicServices: () -> Void = {
        DispatchQueue.global(qos: .utility).async { NSUpdateDynamicServices() }
    }
    private var servicesRefreshed = false

    /// Refreshes the Services registry once per process, however often it is called.
    func refreshServicesRegistry() {
        guard !servicesRefreshed else { return }
        servicesRefreshed = true
        updateDynamicServices()
    }

    /// `onOpenURL` passes on only the first file of a Finder hand-over of several (seen on the
    /// probe: two files, one call). The open-documents Apple event it is answering still lists
    /// them all, so they are read from there, then gathered until the next turn: the import sheet
    /// takes the first readable one and the rest are counted.
    func receiveOpenedFile(_ url: URL) {
        let listed = Self.fileURLs(inOpenEvent: NSAppleEventManager.shared().currentAppleEvent)
        let files = listed.contains { $0.standardizedFileURL == url.standardizedFileURL } ? listed : [url]
        let first = openedFiles.isEmpty
        for file in files where !openedFiles.contains(where: { $0.standardizedFileURL == file.standardizedFileURL }) {
            openedFiles.append(file)
        }
        guard first else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let urls = openedFiles
            openedFiles = []
            openDocuments(urls)
        }
    }

    /// The file URLs an open-documents (`odoc`) Apple event carries, in order; none for any
    /// other event.
    nonisolated static func fileURLs(inOpenEvent event: NSAppleEventDescriptor?) -> [URL] {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEOpenDocuments),
              let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return [] }
        guard list.numberOfItems > 0 else { return list.fileURLValue.map { [$0] } ?? [] }
        return (1...list.numberOfItems).compactMap { list.atIndex($0)?.fileURLValue }
    }

    /// Finder's Open With and the "Make an Audiobook with Baton" service end here:
    /// the import sheet over Clippings, the path File > Import Document… takes. With Documents
    /// off, or nothing Baton reads, an alert says why and nothing is imported.
    func openDocuments(_ urls: [URL]) {
        let route = commandRouter.openDocuments(urls)
        documentsLog.info("handed \(urls.count, privacy: .public) file(s) from outside: \(String(describing: route), privacy: .private)")
        guard route != .none else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let text = DocumentLibrary.openAlert(for: route) {
            let alert = NSAlert()
            alert.messageText = text.title
            alert.informativeText = text.message
            alert.runModal()
        } else if case let .importSheet(url, others) = route,
                  let notice = DocumentLibrary.othersNotice(opened: url, others: others) {
            music.music.postToast(notice, symbol: "doc.on.doc", seconds: 6)
        }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        ReactionPushNotifications.shared.didRegister(token: token)
    }
    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        ReactionPushNotifications.shared.registrationFailed()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        guard !BatonEnvironment.current.isTesting else { return }
        Task { await ReactionPushNotifications.shared.foreground() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Never under XCTest, same guard as `SparkleUpdater` elsewhere in this file: the unit
        // tests are app-hosted, so this fires inside the test host too, and a live MCP
        // listener, chat bridges, and a network sync scheduler in the test host are exactly
        // the real-world side effects `BatonEnvironment` exists to keep out.
        guard !BatonEnvironment.current.isTesting else { return }
        BrandIcon.shared.start()
        let music = self.music!

        // Expose the composition root to Shortcuts/Siri, same shape as the
        // phone's AppServicesHolder.
        MacIntentServices.model = music
        BatonMCPSpeakTools.sweepStaleTempFiles() // clear orphaned speech clips
        // O3: keep a speech server this Mac used through the old loopback
        // default, if one answers there now. Off the launch path, once, and only on a Mac that
        // had launched Baton before; a fresh install has no candidates and probes nothing.
        let speechCandidates = speechLoopbackCandidates
        if !speechCandidates.isEmpty {
            Task { await SpeechConfig.finishLoopbackMigration(speechCandidates) }
        }

        // A cover-art request that comes back 401 or 403 raises the browse store's own
        // error, which is what the library grid already shows through `ContentStatePlaceholder`.
        // Artwork used to discard the response, so a refused credential looked exactly like a
        // grid that had not finished loading. The store's existing rule applies unchanged:
        // only an auth failure is worth telling someone about, because it is the one that
        // never fixes itself. Debounced inside `ArtworkCache`, or sixty covers would say it
        // sixty times.
        ArtworkCache.shared.onCredentialRefused = { [weak music] in
            music?.musicLibrary.lastError = NavidromeError.unauthorized.errorDescription
        }

        // Read aloud (specs/read-aloud.md). The Services provider is the
        // zero-permission acquisition path — the system hands over another app's
        // selection, so this works on first launch with nothing granted and no
        // hotkey bound. Registering it is free; nothing runs until someone
        // chooses Speak with Baton.
        let coordinator = ReadAloudCoordinator(music: music)
        ScreenTextReader.shared.onCapture = { [coordinator] capture in
            coordinator.read(capture)
        }
        // The file service, "Make an Audiobook with Baton", shares the provider (AppKit takes
        // one) and goes where Finder's Open With goes.
        ScreenTextReader.shared.onDocumentFiles = { [weak self] urls in self?.openDocuments(urls) }
        NSApp.servicesProvider = ScreenTextReader.shared
        refreshServicesRegistry()
        // The hotkey routes through the same capture path as the Services
        // entry, so both get identical source classification and cleaning.
        // `apply()` is a no-op while the key is unbound, which is the default.
        ReadAloudHotKey.shared.onSelection = { text in
            ScreenTextReader.shared.capture(text, from: NSWorkspace.shared.frontmostApplication)
        }
        ReadAloudHotKey.shared.apply()
        readAloud = coordinator

        let scheduler = PreferenceSyncScheduler(model: music)
        scheduler.start()
        syncScheduler = scheduler

        let s = BatonMCPServer(music: music); s.start(); mcpHost.server = s
        // Start the fast-path listener sharing the server's focus registry.
        let sock = BatonControlSocket(focus: s.focus, music: music); sock.start()
        controlSocket = sock
        // Chat bridges, sharing the server's focus registry. `apply()`
        // is a no-op unless the user has configured a platform.
        let chat = RemoteControlService(player: music.music, tools: MCPToolSurface(music: music, focus: s.focus))
        chat.apply()
        remoteHost.service = chat
        // Route spoken-summary notifications ("Play" action) to the engine.
        let notifier = SpeechNotificationDelegate(speech: music.speech, alarms: music.alarms)
        UNUserNotificationCenter.current().delegate = notifier
        SpeechNotifier.registerCategory()
        speechNotifier = notifier
        // Alarm and Timer: Baton's own clock while it runs, and a notification for
        // each alarm in case it is not running at the time.
        music.alarms.start(model: music)
        MacSoundMachine.start(music.soundMachine, alarms: music.alarms.store, music: music.music)
        // Bring up the floating speaking HUD (independent, all-Spaces panel).
        speakingHUD = SpeakingHUDPresenter(model: music)
    }

    /// Tears everything down on quit so the accept threads stop, the control.sock file /
    /// advertised endpoints don't linger, and preference sync's observer + heartbeat task have
    /// somewhere to end. Harmless at quit since the process dies anyway; the point is that a
    /// later "sign out" or "disconnect gateway" path needs one place that stops everything, and
    /// a teardown list missing a member is how that path ships half-done.
    func applicationWillTerminate(_ notification: Notification) {
        guard !BatonEnvironment.current.isTesting else { return }
        music?.music.persistNow() // save queue + playhead on quit
        remote?.stopAll()
        controlSocket?.stop()
        mcp?.stop()
        syncScheduler?.stop()
    }
}

/// The one place the app's `RemoteControlService` lives, so that a *view* can watch it appear.
///
/// An internal task, second round. Building the service at the composition root was necessary and not
/// sufficient: the scenes wrote `.environment(appDelegate.remote)`, and a `Window` scene's
/// content is a value built while `BatonApp.body` is evaluated, which happens once, before
/// AppKit calls `applicationDidFinishLaunching`. So the `nil` that was there at launch was
/// baked into the Settings window's content and nothing ever read the property again: Settings
/// → Remote and → Friend Log showed their "not available" fallback for the whole run, on a
/// build whose control socket and MCP port were provably live. Measured on a clean single
/// probe by reading the window's accessibility tree, not guessed from a screenshot.
///
/// A box that is `@Observable` and never replaced fixes both halves. Its identity is fixed
/// before the scene graph is built, so the scene can bake *it* in safely, and the nil → service
/// transition is read inside a view body, where SwiftUI's observation actually applies.
@MainActor
@Observable
final class RemoteControlHost {
    var service: RemoteControlService?
}

/// The one place the app's `BatonMCPServer` lives, so that Settings > Agents can watch it bind.
/// See `RemoteControlHost` for why a never-replaced box rather than `.environment(appDelegate.mcp)`.
@MainActor
@Observable
final class MCPServerHost {
    var server: BatonMCPServer?
}

/// Puts the app's `RemoteControlService` into the environment from inside a view body.
///
/// The one line that matters is in `body`: every window that shows a remote-control surface
/// wraps its content in this instead of writing `.environment(appDelegate.remote)` in the
/// scene builder. See `RemoteControlHost`.
struct RemoteControlScope<Content: View>: View {
    let host: RemoteControlHost
    /// Optional because only the Settings window shows an MCP surface.
    var mcp: MCPServerHost? = nil
    @ViewBuilder var content: Content

    var body: some View {
        content
            .environment(host.service)
            .environment(mcp?.server)
    }
}

/// Baton — a standalone, free macOS music player extracted from Tonebox.
///
/// The whole player is rooted on a single `MusicModel` (`@Observable`), the same
/// self-contained root Tonebox embeds. Baton owns it directly: no `AppModel`, no
/// recording/sync/AI surface — just playback, a full browser window, and a mini
/// player. (An MCP control server + menu-bar controller arrive in later waves.)
@main
struct BatonApp: App {
    /// Assigned once in `init()`, never with an initial-value expression here. SwiftUI's
    /// `@State` evaluates `= MusicModel()` lazily: reading it inside `init()` built one model
    /// for the delegate, and installing the state built a second for the scene.
    @State private var music: MusicModel

    /// Owns the MCP server, the chat-bridge remote control, read-aloud, and preference sync —
    /// see the type's own doc for why this composition root is a delegate rather than
    /// `BatonApp.init()`.
    @NSApplicationDelegateAdaptor(BatonAppDelegate.self) private var appDelegate

    /// Bridges menu-bar commands (Go / Find / Now Playing) into the main window's state.
    /// Assigned in `init()`, like `music`, because the delegate needs the same instance: the
    /// "Make an Audiobook with Baton" service arrives there, not in a view.
    @State private var commandRouter: BatonCommandRouter

    /// Window id for the custom About panel (opened from the app menu).
    static let aboutWindowID = "baton-about"

    init() {
        #if DEBUG
        GatingNetworkLog.installIfRequested()
        #endif
        // Create the shared NSApplication here, on the main thread, before anything can start
        // work on another thread. `CrashReporting.startIfEnabled()` starts the SDK on a
        // background queue, and if that reaches `NSApplication.shared` first, AppKit
        // initialises on that thread and registers its menu-tracking and modal-panel run loop
        // modes as common modes there instead of on the main run loop. The main queue then
        // never runs while a menu is open, so the menu bar menu opens empty and invisible and
        // the whole app stops responding.
        _ = NSApplication.shared
        // Start opt-in crash reporting if (and only if) the user turned it on
        // and release packaging supplied a complete Crashbox configuration.
        // No-op otherwise. See CrashReporting.
        CrashReporting.startIfEnabled()
        // Before anything asks the cache to hold something. The default is 512KB in
        // memory — about four covers against a 2,600-album library.
        ArtworkCache.configureURLCache()
        // Before `LegacyKeyMigration` writes its marker, which is what tells a Mac that has run
        // Baton before from a fresh install (O3). Never under XCTest.
        let speechCandidates = BatonEnvironment.current.isTesting ? []
            : SpeechConfig.loopbackMigrationCandidates(isExistingInstall: SpeechConfig.looksLikeExistingInstall())
        LegacyKeyMigration.run()
        // Last.fm's "Authorize in browser…" hands its approval page to this hook. Only the
        // iPhone app installed one, so on the Mac the button fetched a token and dropped the
        // page: nothing happened.
        MusicLastFM.openExternalURL = { url in Task { @MainActor in NSWorkspace.shared.open(url) } }
        // Start Sparkle's background update scheduler at launch — not lazily from the
        // Settings UI — so a user who just plays music still receives automatic checks.
        // Gated on a genuinely-live channel so a placeholder-key dev build stays dormant.
        //
        // Never under XCTest. The unit tests are app-hosted, so this `init` runs inside the
        // test host — which meant every `scripts/test.sh` run started a live updater pointed
        // at the public appcast, on the same machine that publishes to it. A test host that
        // can download and install a release is a test host that can end its own process
        // mid-run, and `BatonEnvironment` already exists to keep tests off exactly this kind
        // of real-world side effect (system Now Playing, real defaults, the network).
        if UpdateChannel.isConfiguredFromBundle, !BatonEnvironment.current.isTesting {
            MainActor.assumeIsolated { _ = SparkleUpdater.shared }
        }

        // One model, built once, after the migrations above, and the same instance handed to
        // the scene and to the composition-root delegate (before AppKit can call
        // `applicationDidFinishLaunching` on it). `@State private var music = MusicModel()`
        // built it twice: the read here forced SwiftUI's lazy initial value into a temporary,
        // which went to the delegate, and installing the state ran the initializer again for
        // the scene. Two players then restored the same queue, and the MCP server, control
        // socket, chat bridges and Shortcuts all drove the one the user could not hear
        // The iPhone's `BatonMobileApp` has always done it this way.
        let music = MusicModel()
        _music = State(initialValue: music)
        let router = BatonCommandRouter()
        _commandRouter = State(initialValue: router)
        appDelegate.music = music
        appDelegate.commandRouter = router
        appDelegate.speechLoopbackCandidates = speechCandidates
        music.alarms.router = router
    }

    /// A failed link says so, in the same place a failed drag already does.
    ///
    /// Every way this can go wrong — offline, a locked Keychain, no server yet, an id from a
    /// different server — used to be swallowed by `try?` with no `else`, so the whole feature
    /// had one failure mode and it was "absolutely nothing happens". The app already made
    /// this argument for drag and drop, where `MusicView` posts a toast because "a drop with
    /// no feedback is indistinguishable from a drop that missed". A link is the same shape.
    ///
    /// Static and pure so the wording is testable without a running app: a toast that appears
    /// and says nothing useful is the original defect wearing a hat.
    static func deepLinkFailureText(_ what: String, error: Error? = nil) -> String {
        guard let error else { return what }
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? what : "\(what): \(trimmed)"
    }

    #if DEBUG
    /// Set once the probe's launch link has been handed over, so a second scene does not repeat it.
    @MainActor private static var probeLinkOpened = false
    #endif

    /// Acts on a `baton://` link. Deliberately small, and deliberately reusing what is
    /// already wired: `pendingSourceNavigation` is how the full-screen player's "Playing
    /// from" link already navigates, and `music.music.play` is the same call every row in
    /// the app makes.
    @MainActor
    private func handle(_ link: BatonDeepLink) async {
        // Bring Baton forward whichever way the link goes. Acting on it behind the window the
        // user was actually looking at is its own version of nothing happening.
        NSApp.activate(ignoringOtherApps: true)
        switch link {
        case .share, .mixtape:
            if let invitation = link.invitation { appDelegate.presentIncomingShare(invitation) }
        case .presentPlayer:
            commandRouter.showNowPlayingToken += 1
        case let .playSong(id):
            do {
                let song = try await NavidromeConfig.makeClient().getSong(id: id)
                music.music.play([song], source: .init(label: song.title, kind: .song, id: id))
            } catch {
                music.music.postToast(
                    Self.deepLinkFailureText("Couldn't open that track", error: error),
                    symbol: "exclamationmark.triangle.fill", seconds: 4
                )
            }
        case let .playAlbum(id):
            let songs = await music.musicLibrary.albumSongs(id: id)
            if songs.isEmpty {
                // `albumSongs` swallows its own error and hands back an empty list, so there is
                // nothing more specific to say here than that the album did not come back.
                music.music.postToast(
                    Self.deepLinkFailureText("Couldn't open that album"),
                    symbol: "exclamationmark.triangle.fill", seconds: 4
                )
            } else {
                music.music.play(songs, source: .init(label: "Album", kind: .album, id: id))
            }
        }
    }

    /// Whether the menu-bar icon is shown. False only under tests — see the scene below.
    ///
    /// A binding rather than a conditional scene because `SceneBuilder` would not type-check the
    /// `if`, and `MenuBarExtra(isInserted:)` is the API built for this.
    @State private var menuBarExtraInserted = !BatonApp.isRunningUnderTests

    /// Whether this process is a test host rather than the app someone launched.
    ///
    /// XCTest sets `XCTestConfigurationFilePath` in the environment of the host it injects into,
    /// which is the one signal available *before* any test runs — early enough to decide whether
    /// a scene should exist at all.
    static let isRunningUnderTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        // Main player window. Reuses the chromeless pop-out view Tonebox ships, so the
        // mini player's "expand" deep-link (`openWindow(id: MusicWindowView.windowID)`)
        // resolves to this window.
        Window("Baton", id: MusicWindowView.windowID) {
            MusicWindowView()
                .environment(music)
                .environment(commandRouter)
                // The appearance choice. `MusicView` applies it too, on its outer group, so
                // the view is right wherever it is hosted; here so the rule this app follows
                // is "every window carries it", which is a rule a test can check. Applying an
                // idempotent modifier twice costs nothing; a rule with two exceptions is what
                // let Settings and Help drift in the first place.
                .batonChrome()
                // Every `@AppStorage` below here reads and writes the domain `BatonStorage`
                // resolved — the app's own in a normal launch, a throwaway suite in a probe
                // one. Without this, a probe run's settings would land in the owner's real
                // preferences while its stores wrote elsewhere, which is the half-redirect
                // that makes a sync walk test nothing. Repeated per scene because
                // `defaultAppStorage` is an environment value and each scene has its own.
                .defaultAppStorage(BatonStorage.defaults)
                // Anchor the whole app to Baton brand orange (also installed as the
                // `AccentColor` asset). Brand ⇄ Dynamic rule: chrome + actions are
                // brand; the player wires the dynamic artwork accent explicitly on top.
                .tint(.batonOrange)
                // `baton://` — the front door the Mac never had. Every path behind these
                // links already existed (the router navigates, the engine plays); only the
                // scheme and this handler were missing, so a link that worked on the phone
                // silently did nothing on the desktop. Same `BatonDeepLink` vocabulary as
                // the phone, in Shared/, so the two cannot mean different things by it.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL else { return }
                    if BatonDeepLink.isBrowserOnlyShare(url, shareServer: SongSharing.configuredServer()) { NSWorkspace.shared.open(url); return }
                    guard let link = BatonDeepLink(url: url, shareServer: SongSharing.configuredServer()) else { return }
                    Task { await handle(link) }
                }
                .onOpenURL { url in
                    // A document from Finder's Open With. The delegate gathers the
                    // files of one hand-over, then sends them to the import sheet.
                    if url.isFileURL { appDelegate.receiveOpenedFile(url); return }
                    if BatonDeepLink.isBrowserOnlyShare(url, shareServer: SongSharing.configuredServer()) { NSWorkspace.shared.open(url); return }
                    guard let link = BatonDeepLink(url: url, shareServer: SongSharing.configuredServer()) else { return }
                    Task { await handle(link) }
                }
                #if DEBUG
                // DEBUG probes only: a link the probe acts on once at launch. `open baton://…`
                // would reach the owner's app, which shares this bundle id, so a probe walk of a
                // received song or mixtape hands the link over this way.
                .task {
                    guard BatonStorage.isProbe, !Self.probeLinkOpened,
                          let raw = ProcessInfo.processInfo.environment["BATON_DEBUG_OPEN_LINK"],
                          let url = URL(string: raw), let link = BatonDeepLink(url: url, shareServer: SongSharing.configuredServer()) else { return }
                    Self.probeLinkOpened = true
                    await handle(link)
                }
                #endif
                // The Mac end of queue handoff: ask the server once whether the phone left
                // a queue, and offer it. Saving has always happened; asking never did.
                .macQueueHandoffOffer(model: music)
                #if DEBUG
                // DEBUG only: `scripts/probe-documents-walk.sh` opens the import sheet for a file
                // at launch, rather than driving the menus of an app that shares its bundle id
                // with the owner's. An environment variable, never a launch argument.
                .task {
                    let environment = ProcessInfo.processInfo.environment
                    guard DocumentLibrary.isEnabled() else { return }
                    if environment["BATON_DEBUG_SHOW_CLIPPINGS"] == "1" { commandRouter.pendingTab = .clippings }
                    // Books, and the book probes' sheets, which live there since an internal task.
                    if environment["BATON_DEBUG_SHOW_BOOKS"] == "1" || environment["BATON_DEBUG_OPEN_BOOK"] == "1"
                        || environment["BATON_DEBUG_OPEN_CHANGE_VOICE"] == "book"
                        || environment["BATON_DEBUG_EXPORT_BOOK"] != nil
                        || environment["BATON_DEBUG_OPEN_PRONUNCIATIONS"] == "1" {
                        commandRouter.pendingTab = .books
                    }
                    if let path = environment["BATON_DEBUG_IMPORT_DOCUMENT"] {
                        commandRouter.pendingTab = .books
                        commandRouter.pendingDocumentImport = path.hasPrefix("http")
                            ? URL(string: path) : URL(fileURLWithPath: path)
                    }
                }
                #endif
                // DEBUG only, and nothing in a release build: lends `openWindow` to the
                // `-baton.debugOpenWindow` launch flag. See BatonDebugWindows.
                .batonDebugWindowOpener()
                .alarmWindowOpener(music.alarms)
        }
        // Match Tonebox's music window: SwiftUI-managed title-bar hiding, persistent
        // across window reconfiguration (unlike poking NSWindow, which SwiftUI keeps
        // re-drawing as a grey collar). The `MusicWindowConfigurator` inside
        // `MusicWindowView` only hides the traffic-light buttons on top of this.
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1120, height: 760)
        .commands {
            BatonAppCommands(model: music, router: commandRouter)
            GoMenuCommands(router: commandRouter)
            PlaybackMenuCommands(model: music, router: commandRouter)
            // "Check for Updates…" under About (disabled until the appcast
            // channel is live). See SparkleUpdater / UpdateChannel.
            UpdatesMenuCommands()
            // Help menu: "Baton Help" (⌘?) + "What's New", opening the
            // in-app two-pane Help window (BatonHelpView).
            HelpMenuCommands()
        }

        // Detached mini player (⌘⌥M elsewhere; opened via the transport's mini button).
        Window("Mini Player", id: MiniPlayerWindowView.windowID) {
            MiniPlayerWindowView()
                .batonChrome()
                .environment(music)
                .tint(.batonOrange)
                .defaultAppStorage(BatonStorage.defaults)
        }
        .defaultSize(width: 340, height: 132)
        .windowResizability(.contentSize)

        // Custom About panel — a small, non-resizable utility window opened from
        // the app menu's "About Baton" item (see `BatonAppCommands`).
        Window("About Baton", id: Self.aboutWindowID) {
            BatonAboutView()
                .batonChrome()
                .defaultAppStorage(BatonStorage.defaults)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        // Unified Settings window (⌘,). Consolidates the former standalone
        // Servers and Equalizer windows into sidebar panes, alongside Playback
        // and About. ⌥⌘E deep-links to the Equalizer pane (see BatonAppCommands).
        Window("Settings", id: BatonSettingsView.windowID) {
            RemoteControlScope(host: appDelegate.remoteHost, mcp: appDelegate.mcpHost) {
                BatonSettingsView()
                    .environment(music)
                    .tint(.batonOrange)
                    .batonChrome()
                    .defaultAppStorage(BatonStorage.defaults)
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 760, height: 560)
        .defaultPosition(.center)

        // Alarm and Timer's editor, opened by "Set Alarm…" and "Start Timer…".
        Window("Alarm", id: MacAlarms.editorWindowID) {
            MacAlarmWindow()
                .environment(music)
                .tint(.batonOrange)
                .batonChrome()
                .defaultAppStorage(BatonStorage.defaults)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 460, height: 520)
        .defaultPosition(.center)

        // The Sound Machine, from the menus.
        Window("Sound Machine", id: MacSoundMachine.windowID) {
            MacSoundMachineWindow()
                .environment(music)
                .tint(.batonOrange)
                .batonChrome()
                .defaultAppStorage(BatonStorage.defaults)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 420, height: 640)
        .defaultPosition(.center)

        // In-app Help window (⌘?). Two-pane help center that renders the
        // bundled HELP.md / FAQ.md guides, with search, callouts, working
        // cross-links, What's New, and guided tours. See BatonHelpView.
        Window("Baton Help", id: BatonHelpView.windowID) {
            BatonHelpView()
                .tint(.batonOrange)
                .batonChrome()
                .defaultAppStorage(BatonStorage.defaults)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1040, height: 660)
        .defaultPosition(.center)

        // The music friend, in its own window rather than a Settings pane — a conversation is
        // something you keep open beside the library, not something you configure. The Mac
        // has been running this agent for the chat bridges all along; this is the first way
        // to talk to it without opening Telegram.
        Window("Music Friend", id: MacMusicFriendView.windowID) {
            RemoteControlScope(host: appDelegate.remoteHost) {
                MacMusicFriendView()
                    .tint(.batonOrange)
                    .batonChrome()
                    .defaultAppStorage(BatonStorage.defaults)
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 520, height: 620)

        // Spoken-summary history — a two-pane window: the history list on the left, the same player
        // card as the floating speaking HUD on the right, so a replay plays inline here.
        Window("Spoken Summaries", id: SpeechHistoryView.windowID) {
            SpeechHistoryView()
                .environment(music)
                .tint(.batonOrange)
                .batonChrome()
                .defaultAppStorage(BatonStorage.defaults)
        }
        .windowResizability(.contentMinSize)
        // First-run size only; thereafter `SummariesWindowAccessor` restores the saved frame
        // (size + position) via AppKit autosave, so the window reopens where you left it.
        .defaultSize(width: 720, height: 560)

        // Always-available menu-bar controller — current track + compact transport,
        // reachable even when every window is closed. Binds to live player state.
        //
        // **Absent under tests, and that is not tidiness.** A gate's test host is this app, so it
        // put a second Baton icon in the menu bar next to the real one, with a Quit item that
        // ends the run. That killed four gate runs before it was understood, and the
        // fix there — `.accessory` at bundle load — hides the Dock icon and the app menu but
        // *not* a `MenuBarExtra`, which is a separate scene and is exactly what an accessory app
        // still shows. A fifth run died the same way afterwards, and the diagnostic named this
        // view in the backtrace.
        //
        // Removing the scene is the only thing that removes the icon. Nothing tests the menu bar
        // extra itself; `BatonMenuBarContent` is covered directly where it matters.
        MenuBarExtra(isInserted: $menuBarExtraInserted) {
            BatonMenuBarContent(model: music, router: commandRouter)
                .defaultAppStorage(BatonStorage.defaults)
        } label: {
            // The label renders whether or not any window is open, which is the only place a
            // probe launched with the main window closed can borrow `openWindow` from.
            BatonMenuBarLabel(model: music)
                .batonDebugWindowOpener()
                // And the alarm's "Keep playing, open player", for the same reason.
                .alarmWindowOpener(music.alarms)
        }
    }
}
