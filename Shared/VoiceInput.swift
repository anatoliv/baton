import AVFoundation
import Foundation
import Observation
import OSLog
import Speech

private let voiceLog = Logger(subsystem: "io.tonebox.baton", category: "VoiceInput")

/// Push-to-talk speech recognition for the music friend. On-device recognition
/// where the language supports it (nothing leaves the phone), with playback ducked
/// through the engine's own audio-focus token protocol — the same mechanism MCP
/// clients use on the Mac — so music pauses while you speak and resumes after.
@MainActor
@Observable
final class VoiceInput {
    enum State: Equatable {
        case idle
        case listening
        case denied(String)
    }

    private(set) var state: State = .idle
    /// Live partial transcript while listening — shown in the input field.
    private(set) var transcript = ""

    @ObservationIgnored private let controller: StreamingPlaybackController
    /// Engine and recognition task, held in a plain non-isolated box so they can be released
    /// from `deinit`. A `@MainActor` type's `deinit` is nonisolated and cannot reach its own
    /// main-actor state (see `ScrobbleService`'s `ScheduledRetries` for the same pattern).
    @ObservationIgnored private let hardware = VoiceInputHardware()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var focusToken: StreamingPlaybackController.AudioFocusToken?

    /// Injectable so a test can simulate "authorization was granted while the view was
    /// away" without touching the real Speech/AVFoundation permission system.
    @ObservationIgnored private let speechAuthorizationStatus: () -> SFSpeechRecognizerAuthorizationStatus
    @ObservationIgnored private let microphonePermission: () -> AVAudioApplication.recordPermission
    /// The two permission requests `start()` awaits, injectable so a test can hold one open and
    /// call `start()` or `stop()` meanwhile. `nil` is the real system request.
    @ObservationIgnored private let requestSpeechAuthorization: (() async -> Bool)?
    @ObservationIgnored private let requestMicrophonePermission: (() async -> Bool)?
    /// True from a `start()` call until it settles. `start()` awaits two permission requests,
    /// and a second tap in that window used to start a second engine and take a second focus
    /// token over the first, leaving the microphone on and the music suspended (C3-12).
    @ObservationIgnored private var isStarting = false
    /// Bumped by `stop()`, so a `start()` still waiting on a permission request knows it was
    /// cancelled and does not open the microphone afterwards.
    @ObservationIgnored private var startGeneration = 0

    #if DEBUG
    /// Incremented on every `stop()` call, including a no-op one. Lets a test confirm the
    /// call happened when the view disappears without needing `start()` to have actually
    /// reached `.listening`, which it never does under test (see `isUnderTest`).
    private(set) var stopCallCountForTesting = 0
    #endif

    init(
        controller: StreamingPlaybackController,
        speechAuthorizationStatus: @escaping () -> SFSpeechRecognizerAuthorizationStatus = { SFSpeechRecognizer.authorizationStatus() },
        microphonePermission: @escaping () -> AVAudioApplication.recordPermission = { AVAudioApplication.shared.recordPermission },
        requestSpeechAuthorization: (() async -> Bool)? = nil,
        requestMicrophonePermission: (() async -> Bool)? = nil
    ) {
        self.controller = controller
        self.speechAuthorizationStatus = speechAuthorizationStatus
        self.microphonePermission = microphonePermission
        self.requestSpeechAuthorization = requestSpeechAuthorization
        self.requestMicrophonePermission = requestMicrophonePermission
    }

    var isListening: Bool { state == .listening }

    /// Re-checks authorization without prompting, and clears a stale `.denied` banner if the
    /// user granted access from Settings since this view was last on screen. Call from
    /// `onAppear` on both friend views. A granted `start()` already overwrites `.denied`
    /// with `.listening`, but nothing previously cleared it just by returning to the tab.
    func refreshAuthorization() {
        guard case .denied = state else { return }
        guard speechAuthorizationStatus() == .authorized, microphonePermission() == .granted else { return }
        state = .idle
    }

    #if DEBUG
    /// Suppresses the speech-recognition permission dialog under UI test. See `start()`.
    ///
    /// Was a bare `-uitestSkipSpeechAuthorization` launch argument. An internal task:
    /// `XCUIApplication.launchArguments` drops a whole `-key value` group about one launch in
    /// four, so the UI tests that need this now set it through `app.launchEnvironment`
    /// instead, read here via `ProcessInfo.processInfo.environment`.
    static let skipSpeechAuthorizationArgument = "uitestSkipSpeechAuthorization"

    /// True in **any** test run, unit or UI — not merely when the environment override was set.
    ///
    /// The override alone was not enough, and the way it failed is worth keeping.
    /// `VoiceInputCrashTests` calls `start()` three times to exercise the dispatch-isolation
    /// crash fix. Those are *unit* tests, so they never see a UI test's launch environment —
    /// and each call raised the speech-permission dialog inside the test host. The dialog
    /// is drawn by SpringBoard and outlives the suite that raised it, so every UI test
    /// scheduled afterwards ran behind a modal alert nobody could tap.
    ///
    /// That is what produced a "twenty-one minute iPad hang" which was neither a hang nor
    /// about the iPad: running the unit suite and the UI suite in one invocation was the
    /// only thing that mattered. The same invocation on a freshly erased iPhone did it too,
    /// and a UI test run on its own passed on both. Ordering, not platform.
    static var isUnderTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment[skipSpeechAuthorizationArgument] != nil
    }
    #endif

    /// Starts listening. Music pauses (audio focus), the session flips to
    /// play-and-record, and partial results stream into `transcript`.
    func start() async {
        guard state != .listening, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        startGeneration += 1
        let generation = startGeneration
        transcript = ""

        // `@Sendable`, and it is load-bearing.
        //
        // This class is `@MainActor`, so a closure written here inherits main-actor
        // isolation — but `requestAuthorization` calls back on TCC's XPC queue. Swift's
        // runtime then checks the executor, finds the wrong one, and traps:
        // `BUG IN CLIENT OF LIBDISPATCH: Block was expected to execute on queue
        // [com.apple.main-thread]`. That is a hard crash, not a warning, and it is what
        // happened every time anyone tapped the microphone. `@Sendable` opts the closure
        // out of inheriting the isolation, which is the truth of where it runs.
        #if DEBUG
        // UI tests must never be able to raise this dialog. `simctl privacy` cannot
        // pre-grant speech recognition — it is not among the services that command knows —
        // and the alert is drawn by SpringBoard, app-modal, so it blocks every subsequent
        // tap no matter which screen is behind it.
        //
        // That is not hypothetical. On iPad, where the layout differs, a stray tap reached
        // the Friend tab's microphone; the dialog went up on the setup screen and three
        // tests then burned their timeouts behind it, twenty-one minutes of what looked
        // exactly like a hang. Mirrors `-uitestBypassBiometrics`; never in a release build.
        if Self.isUnderTest, requestSpeechAuthorization == nil {
            state = .denied("Speech recognition is disabled under test.")
            return
        }
        #endif

        let speechAuthorized: Bool
        if let requestSpeechAuthorization {
            speechAuthorized = await requestSpeechAuthorization()
        } else {
            speechAuthorized = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        }
        guard generation == startGeneration else { return }  // stopped while asking
        guard speechAuthorized else {
            state = .denied("Speech recognition isn't allowed. Enable it in Settings → Privacy.")
            return
        }
        let micAllowed: Bool
        if let requestMicrophonePermission {
            micAllowed = await requestMicrophonePermission()
        } else {
            micAllowed = await AVAudioApplication.requestRecordPermission()
        }
        guard generation == startGeneration else { return }  // stopped while asking
        guard micAllowed else {
            state = .denied("Microphone access isn't allowed. Enable it in Settings → Privacy.")
            return
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            state = .denied("Speech recognition isn't available right now.")
            return
        }

        // Pause the music through the focus protocol so stopping restores it —
        // including the generation guard against racing user taps.
        focusToken = controller.acquireAudioFocusSuspend(owner: "voice-input")

        do {
            // Shaping the audio session is an iOS concern. macOS has no `AVAudioSession` at
            // all — the system arbitrates input and output itself, and an app that wants the
            // microphone simply asks for it. Everything below this guard is identical on
            // both platforms, which is why this file is shared rather than duplicated.
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers])
            try session.setActive(true)
            #endif

            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            // Same reason: the tap runs on the audio thread, never the main one.
            // `installTap` raises rather than returns when it refuses the format, for example
            // one read just before the input device changed. Uncaught, that raise unwinds
            // through this main-actor task and corrupts the thread's concurrency state, the
            // Mac 0.20.16 crash class (see `ObjCException`). Thrown instead, it takes the
            // `catch` below: focus released, session restored, the microphone never started,
            // and this engine, never started either, goes away with the scope, so the next
            // tap builds a fresh one.
            try ObjCException.throwing {
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
                    request.append(buffer)
                }
            }
            engine.prepare()
            try engine.start()

            hardware.engine = engine
            self.request = request
            state = .listening

            // And again: the recogniser reports on its own queue. The hop to the main
            // actor below is deliberate and sufficient — inheriting isolation here would
            // trap before ever reaching it.
            hardware.task = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let failed = error != nil
                Task { @MainActor in
                    guard let self else { return }
                    if let text { self.transcript = text }
                    if isFinal || failed { self.finishListening() }
                }
            }
        } catch {
            voiceLog.error("voice start failed: \(error.localizedDescription, privacy: .public)")
            releaseFocusAndRestoreSession()
            // A caught raise carries AVFAudio's internal assertion text, which is for the log.
            let reason = error is ObjCException.Raised
                ? "the input device changed or isn't ready. Try again."
                : error.localizedDescription
            state = .denied("Couldn't start the microphone: \(reason)")
        }
    }

    /// Stops listening and returns the final transcript (empty when nothing was heard).
    @discardableResult
    func stop() -> String {
        #if DEBUG
        stopCallCountForTesting += 1
        #endif
        // Also cancels a start() still waiting on a permission request.
        startGeneration += 1
        guard state == .listening else { return transcript }
        request?.endAudio()
        finishListening()
        return transcript
    }

    private func finishListening() {
        guard hardware.engine != nil || hardware.task != nil else { return }
        hardware.releaseAll()
        request = nil
        releaseFocusAndRestoreSession()
        if state == .listening { state = .idle }
    }

    private func releaseFocusAndRestoreSession() {
        // Back to the playback shape BEFORE releasing focus, so an auto-resume
        // plays through the right session.
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            voiceLog.error("session restore failed: \(error.localizedDescription, privacy: .public)")
        }
        #endif
        if let token = focusToken {
            _ = controller.releaseAudioFocus(token)
            focusToken = nil
        }
    }
}

/// Holds the audio engine and recognition task so they can be released from `deinit` when
/// `VoiceInput` itself is deallocated without `stop()` having run first: the friend view
/// or window going away before `onDisappear` fires, or the object being replaced outright.
/// A plain, non-isolated class. A `@MainActor` type's `deinit` is nonisolated and cannot
/// reach its own main-actor state, so `VoiceInput` could not do this release directly.
///
/// This only covers the microphone and the recognition task, the literal hardware the mic
/// indicator reflects. Releasing the audio-focus token also needs `StreamingPlaybackController`,
/// which is `@MainActor`-isolated business logic (it can resume playback), not something to
/// invoke from an unpredictable deallocation context. The focus token is released by the
/// normal `stop()` path instead, which `.onDisappear` calls on both friend views. This box
/// is the backstop for the case that path is skipped.
private final class VoiceInputHardware: @unchecked Sendable {
    var engine: AVAudioEngine?
    var task: SFSpeechRecognitionTask?

    func releaseAll() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        task?.cancel()
        engine = nil
        task = nil
    }

    deinit { releaseAll() }
}
