import BatonDocuments
import BatonSpeech
import BatonSubsonicKit
import XCTest
@testable import Baton

/// Lane C of `specs/self-hosted-services-gating.md`: with no speech server
/// stored, the Mac sends nothing and says so, rather than trying a localhost guess first.
///
/// Every request here would have to go through `SpeechService`, whose guard is proven to send
/// nothing in `BatonSpeechTests.LoopbackMigrationTests`; these pin what each caller does with
/// the "not set up" answer.
@MainActor
final class SpeechNotSetUpTests: XCTestCase {
    private var suite: UserDefaults!

    @MainActor private final class PostBox { var bodies: [String] = [] }
    private var posts = PostBox()

    override func setUp() {
        suite = UserDefaults(suiteName: ThrowawayDefaults.name("speech-not-set-up"))!
        SpeechConfig.defaults = suite
        // Deliver as a notification only, and never a real one: nothing speaks during a test.
        SpeechConfig.announceImmediately = false
        SpeechConfig.alertWithNotification = true
        SpeechConfig.alertWithBanner = false
        posts = PostBox()
        let box = posts
        BatonMCPSpeakTools.postNotification = { text, _ in
            box.bodies.append(text)
            return .delivered
        }
    }

    override func tearDown() {
        SpeechConfig.defaults = .standard
        BatonMCPSpeakTools.postNotification = { await SpeechNotifier.post(text: $0, utterance: $1) }
    }

    // MARK: - speak_summary

    /// No host means the system voice, whatever the fallback switch says: there is no server to
    /// fall back from. With the fallback off this used to fail the tool call outright.
    func testASummaryWithNoServerSetUpUsesTheSystemVoiceEvenWithTheFallbackOff() async throws {
        SpeechConfig.fallbackEnabled = false
        XCTAssertFalse(SpeechConfig.hasStoredHost(for: .kokoro))
        let music = MusicModel()

        let reply = try await BatonMCPSpeakTools.run(["text": "Deploy finished.", "mode": "notify"], music)

        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        XCTAssertEqual(payload["engine"] as? String, "system")
        XCTAssertEqual(payload["delivered"] as? [String], ["notified"])
        XCTAssertNil(music.speechHistory.entries.first?.voice, "a system-voice summary records no server voice")
        XCTAssertEqual(posts.bodies, ["Deploy finished."])
    }

    // MARK: - Read aloud

    /// A reading with no server set up is read in the system voice from the first chunk on, and
    /// is never stopped for want of a fallback. A real server failure keeps its old handling.
    func testReadAloudTreatsNotSetUpAsTheSystemVoiceAndAFailureAsBefore() {
        let notSetUp = SpeechService.SynthError.notSetUp(.kokoro)
        XCTAssertEqual(ReadAloudCoordinator.afterFailure(notSetUp, fallbackEnabled: false, consecutiveFailures: 1),
                       .systemVoiceForTheRest)
        XCTAssertEqual(ReadAloudCoordinator.afterFailure(notSetUp, fallbackEnabled: true, consecutiveFailures: 1),
                       .systemVoiceForTheRest)

        let down = SpeechService.SynthError(message: "Couldn't reach the kokoro TTS service")
        XCTAssertEqual(ReadAloudCoordinator.afterFailure(down, fallbackEnabled: false, consecutiveFailures: 1), .stop)
        XCTAssertEqual(ReadAloudCoordinator.afterFailure(down, fallbackEnabled: true, consecutiveFailures: 1),
                       .systemVoiceForThisChunk)
        XCTAssertEqual(ReadAloudCoordinator.afterFailure(down, fallbackEnabled: true, consecutiveFailures: 2),
                       .systemVoiceForTheRest)
    }

    // MARK: - Interpreter

    private let headphones = InterpreterDevices.Device(uid: "fixture-headphones", name: "Headphones", id: 1, input: false, output: true, virtual: false)
    private let virtualMic = InterpreterDevices.Device(uid: "fixture-loopback", name: "Virtual microphone", id: 2, input: true, output: true, virtual: true)

    /// Kokoro with no `tts_url` and no stored host is refused before any route is built,
    /// instead of opening a session whose every sentence would fail against a localhost guess.
    func testTheInterpreterRefusesKokoroWithNoHostBeforeBuildingAnything() async {
        let music = MusicModel()
        let devices = [headphones, virtualMic]
        var routesMade = 0
        let hub = BatonInterpreterHub(devices: { devices }, makeRoute: { _ in
            routesMade += 1
            throw InterpreterRouteError.cancelled
        })
        do {
            _ = try await hub.open(["incoming_device_uid": headphones.uid, "outgoing_device_uid": virtualMic.uid,
                                    "voice_engine": "kokoro"], music: music, focus: BatonAudioFocusRegistry())
            XCTFail("Kokoro with nothing set up should be refused")
        } catch {
            XCTAssertTrue("\(error)".contains("Settings"), "the refusal should say where to set it up: \(error)")
        }
        XCTAssertEqual(routesMade, 0)
        XCTAssertFalse(hub.isActive)
        XCTAssertFalse(music.speech.interpretationActive)
    }

    /// The stored Kokoro host is the default, and an explicit `tts_url` still works on its own.
    func testTheInterpreterTTSURLFollowsTheStoredKokoroHost() {
        XCTAssertNil(BatonInterpreterHub.kokoroURL(argument: nil))
        XCTAssertNil(BatonInterpreterHub.kokoroURL(argument: "  "))
        XCTAssertEqual(BatonInterpreterHub.kokoroURL(argument: "http://tts.example:8880"), "http://tts.example:8880")
        SpeechConfig.kokoroBaseURL = "http://speech-box.local:8880"
        XCTAssertEqual(BatonInterpreterHub.kokoroURL(argument: nil), "http://speech-box.local:8880")
        XCTAssertEqual(BatonInterpreterHub.kokoroURL(argument: "http://tts.example:8880"), "http://tts.example:8880")
    }

    // MARK: - Ollama

    /// Ollama on this Mac is asked only when the person has saved an Ollama source.
    func testOllamaIsProbedOnlyWhenAnOllamaSourceIsSaved() async {
        var probes = 0
        let none = await VoiceSuggestions.ollamaModelToOffer(saved: [], detect: { probes += 1; return "qwen3:4b" })
        XCTAssertNil(none)
        let lmStudio = ModelSource(name: "LM Studio", provider: .openAICompatible,
                                   baseURL: LocalModelServers.lmStudioBaseURL, model: "m", contextTokens: 4_096)
        let other = await VoiceSuggestions.ollamaModelToOffer(saved: [lmStudio], detect: { probes += 1; return "qwen3:4b" })
        XCTAssertNil(other)
        XCTAssertEqual(probes, 0, "no Ollama source saved, so nothing should be asked")

        let ollama = ModelSource(name: "Ollama", provider: .ollama,
                                 baseURL: LocalModelServers.ollamaBaseURL, model: "qwen3:4b", contextTokens: 8_192)
        let found = await VoiceSuggestions.ollamaModelToOffer(saved: [ollama], detect: { probes += 1; return "llama3:8b" })
        XCTAssertEqual(found, "llama3:8b")
        XCTAssertEqual(probes, 1)
    }
}
