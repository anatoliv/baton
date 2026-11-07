import BatonSubsonicKit
import SwiftUI
import UIKit
import UserNotifications

/// Receives background transfer completion and APNs registration callbacks.
/// Transfer handlers run once their session's queued delegate events have replayed;
/// notification callbacks forward to the explicitly configured opt-in coordinator.
final class BatonAppDelegate: NSObject, UIApplicationDelegate {
    private let notificationDelegate = BatonNotificationDelegate()
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        ReactionPushNotifications.shared.didRegister(token: token)
        // The Baton server's book-ready push (specs/book-ready-push.md) gets the same token.
        Task { await BookPushRegistration.shared.didRegister(token: token) }
    }

    /// A book push woke Baton in the background (its `content-available`): bring chapter 1 down
    /// now, so it is there when the notification is tapped. The push already said "Chapter 1 is
    /// ready", so the announcer stays quiet for that book.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let reference = BookPushRegistration.reference(in: userInfo) else { return .noData }
        BookPushRegistration.shared.received(reference: reference)
        await AppServicesHolder.model?.collectBooks()
        return .newData
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        ReactionPushNotifications.shared.registrationFailed()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == BackgroundShareUploadEngine.sessionIdentifier {
            SongSharing.shared.handleBackgroundUploadEvents(completion: completionHandler)
            return
        }
        guard identifier == BackgroundDownloadEngine.sessionIdentifier else { return completionHandler() }
        // UIKit's handler isn't @Sendable-annotated; it must be called on the main
        // thread, which is exactly where the engine invokes it.
        let box = UncheckedSendableBox(completionHandler)
        MusicDownloadStore.shared.backgroundEngine?.backgroundCompletionHandler = { box.value() }
    }
}

@main
struct BatonMobileApp: App {
    @UIApplicationDelegateAdaptor(BatonAppDelegate.self) private var appDelegate
    @State private var model: MobileModel
    @Environment(\.scenePhase) private var scenePhase
    init() {
        #if DEBUG
        GatingNetworkLog.installIfRequested()
        #endif
        // No-op unless the user opted in and release packaging supplied one complete,
        // immutable provider configuration. Initialization runs off the UI thread.
        CrashReporting.startIfEnabled()
        // The default URLCache is 512KB in memory — about four covers. Raised before the
        // first request goes out, or the setting arrives after the cache it was meant to
        // size.
        ArtworkCache.configureURLCache()
        ArtworkCacheOneTimeClear.run(defaults: BatonStorage.defaults, cache: ArtworkCache.byteCache)
        LegacyKeyMigration.run()
        Task { await SongSharing.shared.restoreBackgroundUploads() }
        // Stamp the version a fresh install started on. Without this the What's New marker
        // stayed empty for the life of the install, so the automatic sheet could never fire
        // on any later update — which is every App Store install of 1.0.
        WhatsNewView.stampInstalledVersion()
        #if DEBUG
        // ShareInboxUITests: the share sheet is another app's and cannot be driven from a UI
        // test, so the extension's own writer leaves the share in the real App Group inbox here,
        // before the first activation picks it up. Environment only.
        if let text = ProcessInfo.processInfo.environment["uitestSharedText"], !text.isEmpty {
            _ = try? PendingShareInbox.shared?.writeText(text, originalName: "Shared Pages.txt")
        }
        #endif
        let model = MobileModel()
        _model = State(initialValue: model)
        // The refresh iOS grants while the app is closed, so "Chapter 1 is ready" can arrive
        // with the phone in a pocket (M5.4). Registered before the app finishes launching, as
        // BGTaskScheduler requires.
        MobileDocuments.registerRefresh(collect: { [weak model] in await model?.collectBooks() },
                                        moreToCome: { [weak model] in model?.books.hasUncollected ?? false })
        // The book-ready push talks to the same Baton server the books do, while books are on.
        BookPushRegistration.shared.client = { [weak model] in
            guard let model, model.documentsSwitch.isOn else { return nil }
            return model.gatewayBookClient()
        }
        // Expose the composition root to Siri/Shortcuts intents (in-process).
        AppServicesHolder.model = model
        // Wire the shared transport intents to the live engine. They are declared in
        // Sources/Shared so the widget can *offer* them; only the app can *do* them.
        TransportIntentHandler.resume = { [weak model] in model?.music.resume() }
        TransportIntentHandler.pause = { [weak model] in model?.music.pause() }
        TransportIntentHandler.togglePlayPause = { [weak model] in
            guard let model else { return }
            model.music.isPlaying ? model.music.pause() : model.music.resume()
        }
        TransportIntentHandler.next = { [weak model] in model?.music.next() }
        TransportIntentHandler.previous = { [weak model] in model?.music.previous() }
        TransportIntentHandler.toggleLike = { [weak model] in
            guard let model, let song = model.music.nowPlaying else { return }
            Task { await model.musicLibrary.toggleLike(song) }
        }
        // Alarm and Timer: the in-app clock, and AlarmKit or notifications for
        // when Baton is not running. Started here so an alarm's Play that launched the app is
        // answered as soon as the model exists.
        model.alarms.start(model: model)
        model.startSoundMachine()
        SoundMachineIntentHandler.start = { [weak model] sound, minutes in
            model?.startSoundMachine(sound: sound, minutes: minutes) ?? "Baton isn't ready yet."
        }
        SoundMachineIntentHandler.stop = { [weak model] in model?.soundMachine.stop() }
    }
    var body: some Scene {
        WindowGroup {
            RootTabView(model: model)
                // Every `@AppStorage` below here reads the domain `BatonStorage` resolved: the
                // app's own normally, a throwaway suite when launched with `-baton.defaultsSuite`.
                // On the phone the container is already isolated per install, so this matters less
                // than on the Mac — but the two apps share these views, and a rule that holds on
                // one platform only is the kind that drifts.
                .defaultAppStorage(BatonStorage.defaults)
                // Setup is a gate, not a tab: with neither a server nor the demo
                // there is nothing any other screen could show.
                .fullScreenCover(isPresented: Binding(
                    get: { model.showsSetup },
                    set: { model.showsSetup = $0 }
                )) {
                    OnboardingView(onConnected: {
                        model.showsSetup = false
                        model.endDemo()
                        Task { await model.warmLibrary() }
                    }, onTryDemo: {
                        model.startDemo()
                    })
                }
                .task { await model.restoreSession() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    Task {
                        await SongSharing.shared.restoreBackgroundUploads()
                        await ReactionPushNotifications.shared.foreground()
                    }
                }
                // The keep-awake preference only means anything if it survives a relaunch
                // — a toggle that resets whenever the app restarts is a suggestion.
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled =
                        BatonStorage.defaults.bool(forKey: "baton.display.keepAwake")
                }
                // Links and files handed to the app are routed by `RootTabView`, which knows its
                // scene, so a received song is presented in the window it was opened in.
                //
                // A book that arrived while the phone was away comes down the next time it is
                // looked at, not on a timer; the background refresh covers the pocket.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    Task {
                        await model.collectBooks()
                        // A fresh token, or the first one after permission (specs/book-ready-push.md).
                        await BookPushRegistration.shared.activate()
                    }
                    // An alarm or timer that went off while Baton was away plays now, within
                    // its grace, as the spec says.
                    model.alarms.appBecameActive()
                }
                // Something shared to "Baton" from another app waits in the App Group inbox,
                // since a share extension cannot open the app; the oldest opens here.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { ImportLifecycleTrace.record(.activation, generation: model.importGeneration) }
                    #if DEBUG
                    if phase == .background { UITestShareWhenAway.writeOnce() }
                    #endif
                    // The import screen's watch runs whichever screen is up. Away from the
                    // foreground it slows to once a minute: while music keeps Baton alive, chapter 1
                    // still comes down promptly and is announced.
                    if phase == .background { model.books.enterBackground() }
                    if phase == .active { model.books.enterForeground() }
                    // An audio file shared to Baton opens Add Music (specs/add-music.md), whether or
                    // not documents are on; `inboxClaim` says which kinds may be taken now.
                    guard phase == .active,
                          let kinds = MobileDocuments.inboxClaim(documentsOn: MobileDocuments.isEnabled(),
                                                                 documentPending: model.pendingDocumentImport != nil,
                                                                 addMusicPending: model.addMusicRequest != nil),
                          let shared = MobileDocuments.claimSharedImport(kinds: kinds) else { return }
                    if AddMusicSheet.isAudioFile(shared) {
                        model.addMusicRequest = AddMusicRequest(file: shared)
                    } else {
                        model.offerImport(shared)
                    }
                }
                // The import screen itself is presented by `RootTabView`, in the one sheet it
                // shares with What's New, so the two never race at launch.
        }
    }

}


#if DEBUG
/// ImportOverSheetUITests: a share that arrives while Baton is away, the way the share
/// extension leaves one when someone shares from another app with Baton's player still open. The
/// test opens a screen, goes Home and comes back, and the real activation pickup finds it. Written
/// by the extension's own writer on the first trip to the background, once per launch.
/// Environment only.
@MainActor
enum UITestShareWhenAway {
    static let key = "uitestSharedTextWhenAway"
    private static var written = false
    static func writeOnce() {
        guard !written, let text = ProcessInfo.processInfo.environment[key], !text.isEmpty else { return }
        written = true
        _ = try? PendingShareInbox.shared?.writeText(text, originalName: "Shared While Away.txt")
    }
}
#endif

/// The phone's notification delegate: Baton's alarm notifications first, then the
/// reaction pushes it always handled.
///
/// On the main actor. Nonisolated, the async `didReceive` finished on a
/// background thread, and UIKit called the completion iOS hands its Objective-C form from there:
/// `UIApplication` asserts that is the main thread and aborted Baton on every tapped
/// "Chapter 1 is ready", seen on a simulator as SIGABRT in
/// `_performBlockAfterCATransactionCommitSynchronizes:`.
@MainActor
final class BatonNotificationDelegate: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    private let reactions = ReactionPushNotificationDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Baton is in front, so its own clock is already playing the alarm: not twice.
        if AlarmNotificationBridge.alarmID(in: notification.request.content) != nil { return [] }
        // A book push with Baton in front: the row in Clippings says it, as for a chapter the
        // watch brings down (specs/book-ready-push.md). Collect now instead of showing it.
        if let reference = BookPushRegistration.reference(in: notification.request.content.userInfo) {
            BookPushRegistration.shared.received(reference: reference)
            Task { await AppServicesHolder.model?.collectBooks() }
            return []
        }
        return await reactions.userNotificationCenter(center, willPresent: notification)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let alarm = AlarmNotificationBridge.response(response) {
            AppServices.shared?.alarms.handle(alarm)
            return
        }
        // A tapped book push: say it was seen, take the person to the book (closing an import
        // screen whose book is already made, `BookPushTap`), and bring its chapter down.
        if let reference = BookPushRegistration.reference(in: response.notification.request.content.userInfo) {
            BookPushRegistration.shared.received(reference: reference)
            AppServicesHolder.model?.openBookPush(reference: reference)
            await AppServicesHolder.model?.collectBooks()
            return
        }
        await reactions.userNotificationCenter(center, didReceive: response)
    }
}

/// Carries a main-thread-only closure across a @Sendable boundary. Safe here because
/// the engine calls it via the main actor.
private struct UncheckedSendableBox: @unchecked Sendable {
    let value: () -> Void
    init(_ value: @escaping () -> Void) { self.value = value }
}
