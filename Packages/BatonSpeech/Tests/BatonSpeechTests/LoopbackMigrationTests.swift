import BatonSubsonicKit
import XCTest
@testable import BatonSpeech

/// O3 in `specs/self-hosted-services-gating.md`: speech hosts are empty by
/// default, and an existing Mac that relied on the old loopback default keeps a server only if
/// one actually answers there. Plus the other half of "not set up means silent": synthesis with
/// no stored host sends nothing.
final class LoopbackMigrationTests: XCTestCase {
    private var suiteName = ""
    private var suite: UserDefaults!
    private var saved: UserDefaults!

    override func setUpWithError() throws {
        suiteName = ThrowawayDefaults.name("BatonSpeechLoopback")
        suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        saved = SpeechConfig.defaults
        SpeechConfig.defaults = suite
        RecordingProtocol.reset()
    }

    override func tearDown() {
        SpeechConfig.defaults = saved
        suite.removePersistentDomain(forName: suiteName)
        RecordingProtocol.reset()
    }

    /// Records every URL the stub was asked for, from any thread.
    private final class Probes: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        let answering: Set<String>
        init(answering: Set<String>) { self.answering = answering }
        func ask(_ url: URL) -> Bool {
            lock.lock(); defer { lock.unlock() }
            urls.append(url)
            return answering.contains(url.absoluteString)
        }
        var asked: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
    }

    // MARK: - Who gets migrated

    /// A fresh install has nothing to keep, and a fresh install probes nothing.
    func testAFreshInstallProbesNothingAndIsMarkedDone() async {
        XCTAssertFalse(SpeechConfig.looksLikeExistingInstall(suite))
        let candidates = SpeechConfig.loopbackMigrationCandidates(isExistingInstall: false)
        XCTAssertEqual(candidates, [])
        XCTAssertTrue(suite.bool(forKey: SpeechConfig.loopbackMigrationKey))
        XCTAssertEqual(SpeechConfig.kokoroBaseURL, "")
    }

    func testAnInstallThatHasLaunchedBeforeIsRecognised() {
        suite.set(true, forKey: "baton.migration.legacyKeys.v1")
        XCTAssertTrue(SpeechConfig.looksLikeExistingInstall(suite))
    }

    #if os(macOS)
    /// The owner's case: a working loopback setup that was never stored keeps working, and a
    /// server that does not answer is not invented.
    func testAnExistingMacKeepsOnlyTheLoopbackServersThatAnswer() async {
        let candidates = SpeechConfig.loopbackMigrationCandidates(isExistingInstall: true)
        XCTAssertEqual(candidates.map(\.address),
                       ["http://127.0.0.1:8880", "http://127.0.0.1:8004", "http://127.0.0.1:8001"])
        XCTAssertFalse(suite.bool(forKey: SpeechConfig.loopbackMigrationKey), "not done until the probes ran")

        let probes = Probes(answering: ["http://127.0.0.1:8880/v1/audio/voices", "http://127.0.0.1:8001/models/list"])
        let stored = await SpeechConfig.finishLoopbackMigration(candidates, answers: { probes.ask($0) })

        XCTAssertEqual(SpeechConfig.kokoroBaseURL, "http://127.0.0.1:8880")
        XCTAssertEqual(SpeechConfig.chatterboxBaseURL, "", "nothing answered on 8004, so nothing is stored")
        XCTAssertNil(suite.object(forKey: SpeechConfig.chatterboxHostKey))
        XCTAssertEqual(SpeechConfig.whisperBaseURL, "http://127.0.0.1:8001", "the second Whisper route counts")
        XCTAssertEqual(stored.count, 2)
        XCTAssertTrue(suite.bool(forKey: SpeechConfig.loopbackMigrationKey))

        // One time only: a later launch asks nothing, even with the Chatterbox key still absent.
        XCTAssertEqual(SpeechConfig.loopbackMigrationCandidates(isExistingInstall: true), [])
    }

    /// A stored address is the person's, whatever it is: a host on their network, or an empty
    /// field they cleared. Neither is probed nor overwritten.
    func testStoredAddressesAndClearedFieldsAreLeftAlone() async {
        let lanHost = "http://speech-box.local:8880"
        SpeechConfig.kokoroBaseURL = lanHost
        SpeechConfig.whisperBaseURL = ""

        let candidates = SpeechConfig.loopbackMigrationCandidates(isExistingInstall: true)
        XCTAssertEqual(candidates.map(\.key), [SpeechConfig.chatterboxHostKey])

        let probes = Probes(answering: ["http://127.0.0.1:8004/v1/audio/voices"])
        await SpeechConfig.finishLoopbackMigration(candidates, answers: { probes.ask($0) })

        XCTAssertEqual(SpeechConfig.kokoroBaseURL, lanHost)
        XCTAssertEqual(SpeechConfig.whisperBaseURL, "")
        XCTAssertEqual(SpeechConfig.chatterboxBaseURL, "http://127.0.0.1:8004")
        XCTAssertEqual(probes.asked.map(\.absoluteString), ["http://127.0.0.1:8004/v1/audio/voices"])
    }

    /// An address typed while the probe was out wins over the probe's answer.
    func testAnAddressEnteredDuringTheProbeIsNotOverwritten() async {
        let candidates = SpeechConfig.loopbackMigrationCandidates(isExistingInstall: true)
        let typed = "http://tts.example:8880"
        await SpeechConfig.finishLoopbackMigration(candidates, answers: { url in
            SpeechConfig.kokoroBaseURL = typed
            return true
        })
        XCTAssertEqual(SpeechConfig.kokoroBaseURL, typed)
    }
    #endif

    // MARK: - The probe itself

    func testTheProbeCountsOnlyATwoHundredAnswer() async {
        let session = RecordingProtocol.session()
        let url = URL(string: "http://127.0.0.1:8880/v1/audio/voices")!
        RecordingProtocol.status = 200
        let up = await SpeechConfig.loopbackAnswers(url, session: session)
        XCTAssertTrue(up)
        RecordingProtocol.status = 404
        let wrongKind = await SpeechConfig.loopbackAnswers(url, session: session)
        XCTAssertFalse(wrongKind, "something else listening on the port is not the server")
        RecordingProtocol.status = nil
        let down = await SpeechConfig.loopbackAnswers(url, session: session)
        XCTAssertFalse(down)
    }

    // MARK: - Not set up means silent

    /// No stored host: no request at all, and an error that says "not set up" so callers go
    /// straight to the system voice instead of treating it as a server failure.
    func testSynthesisWithNoStoredHostSendsNothing() async {
        let session = RecordingProtocol.session()
        RecordingProtocol.status = 200
        for engine in [SpeechConfig.Engine.kokoro, .chatterbox] {
            do {
                _ = try await SpeechService.synthesize(text: "Hello.", voice: .init(engine: engine, voice: "v"), session: session)
                XCTFail("synthesis with no host should not succeed")
            } catch let error as SpeechService.SynthError {
                XCTAssertTrue(error.isNotSetUp, error.message)
            } catch {
                XCTFail("unexpected \(error)")
            }
            do {
                _ = try await SpeechService.listVoices(engine: engine, session: session)
                XCTFail("listing voices with no host should not succeed")
            } catch let error as SpeechService.SynthError {
                XCTAssertTrue(error.isNotSetUp, error.message)
            } catch {
                XCTFail("unexpected \(error)")
            }
        }
        XCTAssertEqual(RecordingProtocol.requests, [], "not set up means no request")
    }

    /// A stored host is still called, so the guard is about setup and nothing else.
    func testAStoredHostIsStillCalled() async throws {
        SpeechConfig.kokoroBaseURL = "http://tts.example:8880"
        let session = RecordingProtocol.session()
        RecordingProtocol.status = 200
        RecordingProtocol.body = Data([0x52, 0x49, 0x46, 0x46])
        let audio = try await SpeechService.synthesize(text: "Hello.", voice: .init(engine: .kokoro, voice: "af_heart"), session: session)
        XCTAssertEqual(audio.count, 4)
        XCTAssertEqual(RecordingProtocol.requests.map(\.absoluteString), ["http://tts.example:8880/v1/audio/speech"])
    }
}

/// A transport that records requests and answers with a fixed status, or fails when `status` is
/// nil.
final class RecordingProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status: Int?
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) private static var recorded: [URL] = []
    private static let lock = NSLock()

    static var requests: [URL] { lock.lock(); defer { lock.unlock() }; return recorded }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        recorded = []; status = nil; body = Data()
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        if let url = request.url { Self.recorded.append(url) }
        let status = Self.status, body = Self.body
        Self.lock.unlock()
        guard let status, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
