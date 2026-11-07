import BatonPlaybackKit
import BatonShareKit
import BatonSpeech
import BatonSubsonicKit
import BatonSubsonicModels
import XCTest
@testable import Baton

@MainActor
final class FreshInstallServicesTests: XCTestCase {
    private var defaults: UserDefaults!
    private var previousSpeechDefaults: UserDefaults!
    private var folder: URL!

    override func setUpWithError() throws {
        defaults = ThrowawayDefaults.make("fresh-services")
        previousSpeechDefaults = SpeechConfig.defaults
        SpeechConfig.defaults = defaults
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FreshServicesRecorder.reset()
        URLProtocol.registerClass(FreshServicesRecorder.self)
    }

    override func tearDownWithError() throws {
        URLProtocol.unregisterClass(FreshServicesRecorder.self)
        SpeechConfig.defaults = previousSpeechDefaults
        try FileManager.default.removeItem(at: folder)
    }

    func testRecordingTransportObservesAnActualDefaultSessionRequest() async throws {
        FreshServicesRecorder.reset()
        URLProtocol.registerClass(FreshServicesRecorder.self)
        URLProtocol.registerClass(GatingNetworkObserver.self)
        defer {
            URLProtocol.unregisterClass(GatingNetworkObserver.self)
            URLProtocol.unregisterClass(FreshServicesRecorder.self)
        }
        XCTAssertFalse(GatingNetworkObserver.canInit(with: URLRequest(url: URL(string: "https://recorder-check.invalid/control")!)))
        var request = URLRequest(url: URL(string: "https://recorder-check.invalid/control")!)
        request.timeoutInterval = 2
        do { _ = try await URLSession.shared.data(for: request) } catch {}
        XCTAssertEqual(FreshServicesRecorder.count, 1, "the zero-request assertion needs a working recorder")
    }

    func testAnEmptyInstallHasNoGatewaySpeechSharingOrReportingDestinationEnabled() async throws {
        var tokenReads = 0
        XCTAssertNil(BearerGateway.configured(defaults: defaults, token: { tokenReads += 1; return nil }))
        XCTAssertEqual(tokenReads, 0, "an absent address must not read even a saved Keychain token")
        XCTAssertEqual(SpeechConfig.kokoroBaseURL, "")
        XCTAssertEqual(SpeechConfig.chatterboxBaseURL, "")
        XCTAssertEqual(SpeechConfig.whisperBaseURL, "")
        XCTAssertFalse(SpeechConfig.transcriptionEnabled)
        XCTAssertFalse(SpeechConfig.isTranscriptionConfigured)
        XCTAssertFalse(CrashReporting.isEnabled(in: defaults))
        let sharing = SongSharing(ledgerURL: folder.appendingPathComponent("shares.json"), defaults: defaults)
        XCTAssertFalse(sharing.isSetUp)
        XCTAssertThrowsError(try sharing.client()) { XCTAssertEqual($0 as? SongShareError, .notSetUp) }
        do {
            _ = try await sharing.share(NavidromeSong(id: "fresh", title: "Fixture", duration: 60),
                                        options: .init(), coverArtURL: nil)
            XCTFail("a fresh install must refuse sharing before fetching config or audio")
        } catch { XCTAssertEqual(error as? SongShareError, .notSetUp) }
        XCTAssertEqual(FreshServicesRecorder.count, 0)
    }

    func testSummaryUsesTheSystemVoiceWithoutAnySpeechServerRequest() async throws {
        let previous = BatonMCPSpeakTools.postNotification
        defer { BatonMCPSpeakTools.postNotification = previous }
        var delivered = 0
        BatonMCPSpeakTools.postNotification = { _, _ in delivered += 1; return .delivered }
        // Exercise the real summary route without making an audible or visible notification.
        SpeechConfig.announceImmediately = false
        SpeechConfig.alertWithNotification = true
        SpeechConfig.alertWithBanner = false
        let reply = try await BatonMCPSpeakTools.run(["text": "Fixture summary.", "mode": "notify"], MusicModel())
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        XCTAssertEqual(payload["engine"] as? String, "system")
        XCTAssertEqual(delivered, 1)
        XCTAssertEqual(FreshServicesRecorder.count, 0)
    }
}

private final class FreshServicesRecorder: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return requests }
    static func reset() { lock.lock(); defer { lock.unlock() }; requests = 0 }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.requests += 1; Self.lock.unlock()
        if request.url?.host != "recorder-check.invalid" { XCTFail("A fresh install attempted an unconfigured service request") }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
