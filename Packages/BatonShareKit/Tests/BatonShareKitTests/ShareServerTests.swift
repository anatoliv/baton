@testable import BatonShareKit
import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sharing goes through a share server the user names (specs/self-hosted-services-gating.md,
/// section 4). Nothing in the kit picks one; a link names its own.
final class ShareServerTests: XCTestCase {
    private let id = Base64URL.encode(Data(repeating: 3, count: 16))
    private let key = Data(repeating: 4, count: 16)
    private var fragment: String { Base64URL.encode(key) }
    private let server = URL(string: "https://share.example")!

    /// Default arguments cannot be inspected at runtime. Pin the public source contract;
    /// the app tests separately prove an unconfigured install makes no request.
    func testNoClientDeclaresAnImplicitBaseArgument() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appendingPathComponent("Sources/BatonShareKit")
        for file in ["ShareClient.swift", "ShareContactClient.swift", "ShareReceiverClient.swift",
                     "ShareMixtapeReceiver.swift", "ShareBookClient.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            XCTAssertNil(text.range(of: #"\bbase\s*:\s*URL\??\s*="#, options: .regularExpression), file)
        }
        let link = try String(contentsOf: sources.appendingPathComponent("ShareLink.swift"), encoding: .utf8)
        XCTAssertFalse(link.contains("static let defaultBase"))
    }

    func testAddressIsHTTPSOriginOnly() {
        XCTAssertNil(ShareServer.address(""))
        XCTAssertNil(ShareServer.address("   "))
        XCTAssertNil(ShareServer.address("share.example"), "no scheme")
        XCTAssertNil(ShareServer.address("http://share.example"), "HTTPS only: the install secret travels to it")
        XCTAssertNil(ShareServer.address("http://127.0.0.1:8790"), "a loopback probe is DEBUG-only, never a setting")
        XCTAssertNil(ShareServer.address("https://user@share.example"))
        XCTAssertNil(ShareServer.address("https://user:pw@share.example"))
        XCTAssertNil(ShareServer.address("https://share.example/share"), "a path would be dropped by every client")
        XCTAssertNil(ShareServer.address("https://share.example/?x=1"))
        XCTAssertNil(ShareServer.address("https://share.example/#frag"))
        XCTAssertNil(ShareServer.address("https://"))
        XCTAssertEqual(ShareServer.address("https://share.example"), server)
        XCTAssertEqual(ShareServer.address("  HTTPS://Share.Example/  "), server)
        XCTAssertEqual(ShareServer.address("https://share.example:443"), server)
        XCTAssertEqual(ShareServer.address("https://share.example:8443")?.absoluteString, "https://share.example:8443")
    }

    func testOriginOfALink() {
        XCTAssertEqual(ShareServer.origin(of: URL(string: "https://batonmusic.app/s/\(id)#\(fragment)")!),
                       URL(string: "https://batonmusic.app")!)
        XCTAssertEqual(ShareServer.origin(of: URL(string: "https://Share.Example:8443/m/\(id)#\(fragment)")!)?.absoluteString,
                       "https://share.example:8443")
        XCTAssertNil(ShareServer.origin(of: URL(string: "baton://share/\(id)#\(fragment)")!))
        XCTAssertNil(ShareServer.origin(of: URL(string: "not a link")!))
    }

    func testClientBasesAreAnyHTTPSOriginOrALoopbackProbe() throws {
        XCTAssertNoThrow(try ShareReceiverClient(base: server))
        XCTAssertNoThrow(try ShareReceiverClient(base: URL(string: "http://127.0.0.1:8790")!))
        XCTAssertThrowsError(try ShareReceiverClient(base: URL(string: "http://share.example")!))
        XCTAssertThrowsError(try ShareReceiverClient(base: URL(string: "https://share.example/prefix")!))
        XCTAssertThrowsError(try ShareMixtapeReceiver(base: URL(string: "https://u@share.example")!))
    }

    // MARK: - Receiving (O4)

    func testTheListedHostsAndTheUsersOwnServerAreShareLinksAndNothingElse() throws {
        let own = URL(string: "https://share.example/s/\(id)#\(fragment)")!
        XCTAssertNil(ShareInvitation(url: own), "someone else's server: the browser plays it")
        let invitation = try XCTUnwrap(ShareInvitation(url: own, shareServer: server))
        XCTAssertEqual(invitation.origin, server)
        XCTAssertEqual(invitation.key, key)
        XCTAssertNil(ShareInvitation(url: URL(string: "https://other.example/s/\(id)#\(fragment)")!, shareServer: server))
        XCTAssertNil(ShareInvitation(url: URL(string: "https://share.example.evil.invalid/s/\(id)#\(fragment)")!,
                                     shareServer: server))
        XCTAssertNil(ShareInvitation(url: URL(string: "http://share.example/s/\(id)#\(fragment)")!, shareServer: server))
        XCTAssertNil(ShareInvitation(url: URL(string: "https://share.example:8443/s/\(id)#\(fragment)")!, shareServer: server),
                     "a different port is a different server")
        let ported = URL(string: "https://share.example:8443")!
        XCTAssertEqual(ShareInvitation(url: URL(string: "https://share.example:8443/m/\(id)#\(fragment)")!,
                                       shareServer: ported)?.kind, .mixtape)
        for host in ShareLink.hosts {
            let listed = try XCTUnwrap(ShareInvitation(url: URL(string: "https://\(host)/s/\(id)#\(fragment)")!, shareServer: server))
            XCTAssertEqual(listed.origin, URL(string: "https://\(host)")!, "a received link plays from the server that made it")
        }
        XCTAssertNil(try XCTUnwrap(ShareInvitation(url: URL(string: "baton://share/\(id)#\(fragment)")!)).origin)
    }

    func testBrowserAndLinkURLsUseTheLinksOwnServer() throws {
        let invitation = try XCTUnwrap(ShareInvitation(url: URL(string: "https://share.example/s/\(id)#\(fragment)")!,
                                                       shareServer: server))
        XCTAssertEqual(invitation.browserURL()?.absoluteString, "https://share.example/s/\(id)?web=1#\(fragment)")
        XCTAssertNil(ShareInvitation(id: id, key: key).browserURL(), "no origin and no fallback: nowhere to send it")
        XCTAssertEqual(ShareInvitation(id: id, key: key).browserURL(fallback: server)?.host, "share.example")
        XCTAssertEqual(ShareInvitation(id: id, key: key, kind: .mixtape).url(base: server).absoluteString,
                       "https://share.example/m/\(id)#\(fragment)")
    }

    // MARK: - Shared Links against each link's own server

    private func record(_ id: String, origin: String, expires: TimeInterval = 86400) -> ShareLedger.Record {
        ShareLedger.Record(id: id, link: "\(origin)/s/\(id)#k", songID: "song-\(id)", title: id, artist: "A",
                           isPrivate: false, createdAt: Date(), expiresAt: Date() + expires)
    }

    func testLedgerKnowsEachLinksOrigin() {
        var ledger = ShareLedger()
        ledger.add(record("a", origin: "https://batonmusic.app"))
        ledger.add(record("b", origin: "https://share.example"))
        ledger.add(record("c", origin: "https://batonmusic.app"))
        XCTAssertEqual(Set(ledger.origins), [URL(string: "https://batonmusic.app")!, server])
        XCTAssertEqual(ledger.records.first { $0.id == "b" }?.origin, server)
    }

    func testMergeForOneServerLeavesTheOtherServersLinksAlone() {
        var ledger = ShareLedger()
        ledger.add(record("old-ended", origin: "https://batonmusic.app", expires: -10))
        ledger.add(record("new-ended", origin: "https://share.example", expires: -10))
        ledger.merge([], origin: server)
        XCTAssertEqual(ledger.records.map(\.id), ["old-ended"],
                       "an empty list from one server says nothing about links on another")
        ledger.merge([], origin: URL(string: "https://batonmusic.app")!)
        XCTAssertTrue(ledger.records.isEmpty)
    }

    // MARK: - Private contact

    func testPrivateContactTalksToTheGivenServerOnlyOverHTTPS() async {
        let insecure = ShareContactClient(base: URL(string: "http://share.example")!, secret: "synthetic-install-secret",
                                          session: URLSession(configuration: .ephemeral))
        do { _ = try await insecure.status(); XCTFail("plain HTTP must be refused before any request") }
        catch { XCTAssertEqual(error as? ShareContactClient.Failure, .invalid) }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ContactPeer.self]
        ContactPeer.hosts = []
        let own = ShareContactClient(base: server, secret: "synthetic-install-secret",
                                     session: URLSession(configuration: configuration))
        _ = try? await own.status()
        XCTAssertEqual(ContactPeer.hosts, ["share.example"], "the user's own server, no pinned host")
    }
}

private final class ContactPeer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var hosts: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.hosts.append(request.url?.host ?? "")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: "HTTP/1.1",
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
