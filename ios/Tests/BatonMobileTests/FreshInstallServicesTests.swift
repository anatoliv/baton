import BatonDocuments
import BatonPlaybackKit
import BatonShareKit
import BatonSpeech
import BatonSubsonicKit
import BatonSubsonicModels
import XCTest
@testable import BatonMobile

@MainActor
final class FreshInstallServicesTests: XCTestCase {
    func testRecordingTransportObservesAnActualDefaultSessionRequest() async throws {
        FreshMobileServicesRecorder.reset()
        URLProtocol.registerClass(FreshMobileServicesRecorder.self)
        URLProtocol.registerClass(GatingNetworkObserver.self)
        defer {
            URLProtocol.unregisterClass(GatingNetworkObserver.self)
            URLProtocol.unregisterClass(FreshMobileServicesRecorder.self)
        }
        XCTAssertFalse(GatingNetworkObserver.canInit(with: URLRequest(url: URL(string: "https://recorder-check.invalid/control")!)))
        var request = URLRequest(url: URL(string: "https://recorder-check.invalid/control")!)
        request.timeoutInterval = 2
        do { _ = try await URLSession.shared.data(for: request) } catch {}
        XCTAssertEqual(FreshMobileServicesRecorder.count, 1, "the zero-request assertion needs a working recorder")
    }

    func testAnEmptyInstallDoesNotRequestSharingPushBooksOrTranscription() async throws {
        let defaults = ThrowawayDefaults.make("fresh-mobile-services")
        let previous = SpeechConfig.defaults
        SpeechConfig.defaults = defaults
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FreshMobileServicesRecorder.reset()
        URLProtocol.registerClass(FreshMobileServicesRecorder.self)
        defer {
            URLProtocol.unregisterClass(FreshMobileServicesRecorder.self)
            SpeechConfig.defaults = previous
            try? FileManager.default.removeItem(at: folder)
        }
        let config = AgentConfig(defaults: defaults, secrets: InMemorySecretStore())
        XCTAssertEqual(config.route, .direct)
        XCTAssertEqual(config.gatewayURL, "")
        XCTAssertNil(MobileModel.bearerGateway(address: config.gatewayURL, token: config.gatewayToken))
        XCTAssertEqual(BatonServerSettingsView.summary(config), "Not set up")
        XCTAssertEqual(SpeechConfig.whisperBaseURL, "")
        XCTAssertFalse(SpeechConfig.transcriptionEnabled)
        XCTAssertFalse(SpeechConfig.isTranscriptionConfigured)
        XCTAssertFalse(CrashReporting.isEnabled(in: defaults))
        let clippings = ClippingStore(directory: folder, defaults: defaults)
        let books = HomeServerBooks(directory: folder, clippings: clippings, gateway: { nil })
        let availability = await books.availability()
        XCTAssertEqual(availability, .notConfigured)
        var permissionRequests = 0
        let push = BookPushRegistration(defaults: defaults, client: { nil },
                                        requestPermission: { permissionRequests += 1 })
        await push.activate()
        await push.didRegister(token: Data([1, 2, 3]))
        await push.bookSent()
        XCTAssertFalse(push.isAccepted)
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertNil(defaults.string(forKey: BookPushRegistration.uploadedKey))
        let sharing = SongSharing(ledgerURL: folder.appendingPathComponent("shares.json"), defaults: defaults)
        XCTAssertFalse(sharing.isSetUp)
        XCTAssertThrowsError(try sharing.client()) { XCTAssertEqual($0 as? SongShareError, .notSetUp) }
        do {
            _ = try await sharing.share(NavidromeSong(id: "fresh", title: "Fixture", duration: 60),
                                        options: .init(), coverArtURL: nil)
            XCTFail("sharing must require setup before any request")
        } catch { XCTAssertEqual(error as? SongShareError, .notSetUp) }
        XCTAssertEqual(FreshMobileServicesRecorder.count, 0)
    }
}

private final class FreshMobileServicesRecorder: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return requests }
    static func reset() { lock.lock(); defer { lock.unlock() }; requests = 0 }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.requests += 1; Self.lock.unlock()
        if request.url?.host != "recorder-check.invalid" { XCTFail("A fresh iPhone attempted an unconfigured service request") }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
