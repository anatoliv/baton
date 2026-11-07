import BatonShareKit
import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import XCTest
@testable import BatonMobile

/// Sharing goes through a share server the user sets, and there is none by default
/// (specs/self-hosted-services-gating.md, Lane A). Every share path refuses
/// before any request; earlier links never opt an install into the developer's server;
/// Shared Links manages each link on the server that made it; and links on the user's own server
/// are share links to the app.
@MainActor
final class ShareServerGatingTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var folder: URL!
    private var ledgerURL: URL { folder.appendingPathComponent("SongShares.json") }

    override func setUp() {
        super.setUp()
        suiteName = ThrowawayDefaults.name("share-server-gating")
        defaults = UserDefaults(suiteName: suiteName)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-server-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        SharePeer.reset()
    }

    override func tearDown() {
        URLProtocol.unregisterClass(SharePeer.self)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func record(_ id: String, origin: String) -> ShareLedger.Record {
        ShareLedger.Record(id: id, link: "\(origin)/s/\(id)#k", songID: "song-\(id)", title: id, artist: "A",
                           isPrivate: false, createdAt: Date(), expiresAt: Date() + 86400)
    }

    private func writeLedger(_ records: [ShareLedger.Record]) throws {
        var ledger = ShareLedger()
        for record in records.reversed() { ledger.add(record) }
        try ledger.save(to: ledgerURL)
    }

    // MARK: - A fresh install

    func testAFreshInstallRefusesEveryShareBeforeAnyRequest() async throws {
        let sharing = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertFalse(sharing.isSetUp)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey), "no share server is compiled in")
        URLProtocol.registerClass(SharePeer.self)
        let songs = [NavidromeSong(id: "one", title: "One", duration: 60), NavidromeSong(id: "two", title: "Two", duration: 60)]
        let attempts: [(String, () async throws -> ShareLedger.Record)] = [
            ("song", { try await sharing.share(songs[0], options: .init(), coverArtURL: nil) }),
            ("mixtape", { try await sharing.shareMixtape(songs, title: "Mix", options: .init()) }),
            ("album", { try await sharing.shareCollection(kind: .album, title: "Album", artist: "A", songs: songs,
                                                          cover: nil, options: .init()) }),
        ]
        for (name, attempt) in attempts {
            do {
                _ = try await attempt()
                XCTFail("\(name): shared with no share server")
            } catch {
                XCTAssertEqual(error as? SongShareError, .notSetUp, name)
                XCTAssertEqual(SongShareError.notSetUp.errorDescription,
                               "Sharing needs a share server of your own. Set one up in Settings → Sharing → Share Server.")
            }
        }
        XCTAssertThrowsError(try sharing.client()) { XCTAssertEqual($0 as? SongShareError, .notSetUp) }
        XCTAssertNil(sharing.existingClientForReactionPush())
        XCTAssertEqual(SharePeer.requests.count, 0, "no config, no App Attest, no upload: \(SharePeer.requests)")
        XCTAssertTrue(sharing.ledger.pendingFailures.isEmpty)
    }

    // MARK: - Existing links never opt a device into sharing

    func testEarlierLinksDoNotConfigureTheDevelopersServer() throws {
        try writeLedger([record("old", origin: "https://batonmusic.app")])
        let sharing = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey))
        XCTAssertNil(sharing.server)
        XCTAssertEqual(sharing.ledger.origins, [URL(string: "https://batonmusic.app")!])
    }

    func testExistingLinksNeverReplaceAnExplicitServerOrRestoreAClearedOne() throws {
        try writeLedger([record("old", origin: "https://batonmusic.app")])
        defaults.set("https://share.example", forKey: SongSharing.serverKey)
        _ = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SongSharing.serverKey), "https://share.example")

        defaults.removeObject(forKey: SongSharing.serverKey)
        _ = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey),
                     "cleared by hand: it stays cleared")
    }

    func testAnInstallWhoseLinksAreElsewhereOrNoneStaysEmpty() throws {
        _ = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey), "no links at all")
        defaults.removePersistentDomain(forName: suiteName)
        try writeLedger([record("own", origin: "https://share.example")])
        _ = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: SongSharing.serverKey), "existing links never configure an upload server")
    }

    // MARK: - Shared Links against each link's own server

    func testSharedLinksRefreshAndRevokeEachLinkOnTheServerThatMadeIt() async throws {
        let createdSecret = NavidromeKeychain.secret(account: SongSharing.secretAccount)?.isEmpty != false
        if createdSecret { XCTAssertTrue(NavidromeKeychain.setSecret("synthetic-install-secret", account: SongSharing.secretAccount)) }
        defer { if createdSecret { NavidromeKeychain.deleteSecret(account: SongSharing.secretAccount) } }
        try writeLedger([record("earlier", origin: "https://old.example"), record("newer", origin: "https://new.example")])
        let sharing = SongSharing(ledgerURL: ledgerURL, base: URL(string: "https://new.example")!)
        URLProtocol.registerClass(SharePeer.self)

        await sharing.refresh()
        XCTAssertNil(sharing.refreshError)
        XCTAssertEqual(Set(SharePeer.requests.map(\.host)), ["old.example", "new.example"], "each server is asked about its own links")

        SharePeer.reset()
        try await sharing.revoke("earlier")
        XCTAssertEqual(SharePeer.requests.first?.host, "old.example")
        XCTAssertEqual(SharePeer.requests.first?.method, "DELETE")

        SharePeer.reset()
        let unset = SongSharing(ledgerURL: ledgerURL, defaults: defaults)
        try await unset.revoke("earlier")
        XCTAssertEqual(SharePeer.requests.first?.host, "old.example", "manageable with no share server set at all")
    }

    // MARK: - Receiving (O4)

    func testALinkIsReceivedFromItsOwnServer() throws {
        let own = URL(string: "https://share.example")!
        let link = URL(string: "https://share.example/s/AwMDAwMDAwMDAwMDAwMDAw#BAQEBAQEBAQEBAQEBAQEBA")!
        let invitation = try XCTUnwrap(ShareInvitation(url: link, shareServer: own))
        XCTAssertEqual(SongSharing.receiveBase(for: invitation), own)
        XCTAssertTrue(PendingShareInbox.isBatonShareLink(link, shareServer: own), "not ingested as a page to read")
        XCTAssertFalse(PendingShareInbox.isBatonShareLink(link), "the extension, which has no setting, keeps it without its key")
        XCTAssertFalse(PendingShareInbox.isBatonShareLink(link, shareServer: URL(string: "https://other.example")!))
    }
}

/// Records every request and answers like a share service with no links.
private final class SharePeer: URLProtocol, @unchecked Sendable {
    struct Seen: Equatable { let host: String; let method: String; let path: String }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [Seen] = []
    static var requests: [Seen] { lock.withLock { seen } }
    static func reset() { lock.withLock { seen = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self.seen.append(.init(host: url.host ?? "", method: request.httpMethod ?? "GET", path: url.path)) }
        let body = Data(#"{"shares":[],"mixtapes":[],"books":[]}"#.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                              headerFields: ["Content-Type": "application/json"])!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
