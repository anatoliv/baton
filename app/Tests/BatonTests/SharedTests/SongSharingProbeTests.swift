import BatonShareKit
import BatonSubsonicModels
import Foundation
import XCTest
@testable import Baton

final class SongSharingProbeTests: XCTestCase {
    @MainActor func testSharingHistoryAndToolArgumentsCannotOptIntoPreservation() throws {
        XCTAssertFalse(SongSharing.Options().reviewPreservation)
        let options = try SongSharing.toolOptions(["reviewPreservation": true, "expires_days": 7], from: "Synthetic")
        XCTAssertFalse(options.reviewPreservation)
    }

    func testOrdinaryLaunchCannotRedirectShares() {
        XCTAssertNil(SongSharing.probeBase(isProbe: false,
                                           environment: ["baton.share.baseURL": "http://127.0.0.1:8790"]))
    }

    func testIsolatedProbeCanUseLocalFixture() {
        let local = URL(string: "http://127.0.0.1:8790")!
        XCTAssertEqual(SongSharing.probeBase(isProbe: true,
                                            environment: ["baton.share.baseURL": local.absoluteString]), local)
    }

    func testProbeCannotRedirectToAnExternalOrCredentialBearingURL() {
        for raw in ["https://batonmusic.app", "http://example.com", "http://127.0.0.1.evil.test",
                    "http://person:secret@127.0.0.1:8790", "http://127.0.0.1:8790/other",
                    "http://127.0.0.1:8790?token=secret", "http://127.0.0.1:8790#key", "invalid"] {
            XCTAssertNil(SongSharing.probeBase(isProbe: true, environment: ["baton.share.baseURL": raw]), raw)
        }
    }

    // MARK: - No share server until the owner sets one

    private static let suiteName = "baton.tests.share-server-mac"
    private var defaults: UserDefaults!
    private var folder: URL!

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: Self.suiteName)
        defaults = UserDefaults(suiteName: Self.suiteName)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-server-mac-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suiteName)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    @MainActor func testAFreshInstallHasNoShareServerAndRefusesBeforeAnyRequest() async throws {
        let sharing = SongSharing(ledgerURL: folder.appendingPathComponent("SongShares.json"), defaults: defaults)
        XCTAssertNil(sharing.server)
        XCTAssertFalse(sharing.isSetUp)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey), "a fresh install gets no share server")
        XCTAssertThrowsError(try sharing.client()) { XCTAssertEqual($0 as? SongShareError, .notSetUp) }
        XCTAssertNil(sharing.existingClientForReactionPush())
        RequestRecorder.start()
        defer { RequestRecorder.stop() }
        do {
            _ = try await sharing.share(NavidromeSong(id: "synthetic", title: "Song", duration: 60),
                                        options: .init(), coverArtURL: nil)
            XCTFail("sharing with no share server must refuse")
        } catch {
            XCTAssertEqual(error as? SongShareError, .notSetUp)
        }
        XCTAssertEqual(RequestRecorder.count, 0, "no config, no App Attest, no upload")
        XCTAssertTrue(sharing.ledger.pendingFailures.isEmpty, "a refusal before any request is not a failed share")
    }

    @MainActor func testTheSettingTakesOnlyAnHTTPSOrigin() {
        XCTAssertFalse(SongSharing.setServer("http://share.example", defaults: defaults))
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey))
        XCTAssertTrue(SongSharing.setServer(" https://Share.Example/ ", defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: SongSharing.serverKey), "https://share.example")
        let sharing = SongSharing(ledgerURL: folder.appendingPathComponent("SongShares.json"), defaults: defaults)
        XCTAssertEqual(sharing.server, URL(string: "https://share.example")!)
        XCTAssertTrue(SongSharing.setServer("", defaults: defaults))
        XCTAssertNil(sharing.server, "cleared, and read again without a relaunch")
    }

    private struct RequestRecorder {
        nonisolated(unsafe) static var count = 0
        static func start() { count = 0; URLProtocol.registerClass(Recording.self) }
        static func stop() { URLProtocol.unregisterClass(Recording.self) }
        final class Recording: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { RequestRecorder.count += 1; return false }
        }
    }
}
