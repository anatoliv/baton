@testable import BatonGatewayCore
import BatonMCPProtocol
import BatonShareKit
@testable import BatonShareServer
import Foundation
import XCTest

/// `BATON_SHARE_ALLOWED_SHARERS` (owner decision O1, specs/self-hosted-services-gating.md Lane F,
/// An internal task): only the listed installs may make new links; every other install hears the
/// paused answer the apps already understand, while links that exist keep opening, playing and
/// taking reactions, and their sharer can still list and revoke them. Unset, the server stays open.
final class ShareAllowedSharersConfigurationTests: XCTestCase {
    let key = "BATON_SHARE_ALLOWED_SHARERS"

    func testUnsetOrEmptyLeavesCreationOpen() throws {
        XCTAssertNil(try ShareConfiguration.fromEnvironment([:]).allowedSharers)
        XCTAssertNil(try ShareConfiguration.fromEnvironment([key: ""]).allowedSharers)
        XCTAssertNil(try ShareConfiguration.fromEnvironment([key: "  "]).allowedSharers)
    }

    func testAListOfSharerIDsParsesCommaOrSpaceSeparated() throws {
        let config = try ShareConfiguration.fromEnvironment([key: "0123456789abcdef, fedcba9876543210\naaaaaaaaaaaaaaaa"])
        XCTAssertEqual(config.allowedSharers, ["0123456789abcdef", "fedcba9876543210", "aaaaaaaaaaaaaaaa"])
    }

    func testAMalformedEntryRefusesToStartRatherThanOpeningOrClosingByAccident() {
        for bad in [",", "0123456789ABCDEF", "0123456789abcde", "0123456789abcdef0",
                    "0123456789abcdef,nope", Base64URL.encode(Data(repeating: 7, count: 32))] {
            XCTAssertThrowsError(try ShareConfiguration.fromEnvironment([key: bad]), bad)
        }
    }
}

private struct AllowlistRegistrationAdmission: ReactionPushRegistrationAdmission {
    func admits(ownerDigest: String, deviceID: String, token: Data, topic: String,
                environment: PushEnvironment, proof: Data, now: Int64) -> Bool { true }
}

extension ShareServiceTests {
    var ownerSharerID: String { ShareHash.sharerID(secret: secret) }

    /// The same data directory and clock as `service`, with the given allowlist.
    func allowlistedService(_ ids: Set<String>?, push: Bool = false,
                            change: (inout ShareConfiguration) throws -> Void = { _ in }) throws -> ShareService {
        var config = service.config
        config.allowedSharers = ids
        try change(&config)
        let clock = self.clock!
        guard push else {
            return try ShareService(config: config, salt: DailySalt(random: { Data(repeating: 1, count: 32) }),
                                    clock: { clock.now })
        }
        return try ShareService(config: config,
            reactionPushPolicy: ReactionPushPolicy(enabled: true, key: Data(repeating: 42, count: 32),
                                                  topics: ["io.tonebox.baton.tests": .sandbox]),
            registrationAdmission: AllowlistRegistrationAdmission(), clock: { clock.now })
    }

    func testOnlyAnAllowedSharerCreatesAndAnyOtherInstallHearsSharingIsPaused() throws {
        service = try allowlistedService([ownerSharerID])
        let mine = try makeReadyShare()
        let sealed = try ShareCrypto.seal(Data(count: 5000), key: ShareCrypto.newKey(), purpose: .audio)
        let refused = request("POST", "/v1/share/shares", json: createBody(sealed), secret: otherSecret)
        XCTAssertEqual(refused.status, 503)
        XCTAssertEqual(code(refused), "share_disabled", "the code the apps read as SongShareError.paused")
        XCTAssertFalse(try service.store.sharerExists(digest: ShareHash.secretDigest(otherSecret)),
                       "a refused install is not written down as a sharer")
        XCTAssertEqual(try events("share_created").count, 1)
        XCTAssertEqual(try events().filter { $0["sharer_id"]?.text == ShareHash.sharerID(secret: otherSecret) }.count, 0)
        // The config route is anonymous, so it still says sharing is on: the refusal comes at create.
        XCTAssertEqual(try decode(ShareConfig.self, request("GET", "/v1/share/config")).enabled, true)
        // The owner keeps every sharer route.
        XCTAssertEqual(request("PATCH", "/v1/share/shares/\(mine.id)", json: ["extendBySeconds": 60], secret: secret).status, 200)
        XCTAssertEqual(try decode(ShareList.self, request("GET", "/v1/share/shares", secret: secret)).shares.count, 1)
    }

    func testWithoutTheListEveryInstallMayCreateAsBefore() throws {
        service = try allowlistedService(nil)
        try makeReadyShare()
        try makeReadyShare(secret: otherSecret)
    }

    func testLinksMadeBeforeTheListKeepPlayingAndTheirSharerCanStillRevokeButNotExtend() throws {
        let theirs = try makeReadyShare(secret: otherSecret)
        let expiry = try XCTUnwrap(service.store.share(id: theirs.id)).expiresAt
        service = try allowlistedService([ownerSharerID])

        XCTAssertEqual(request("GET", "/s/\(theirs.id)").status, 200)
        XCTAssertEqual(try decode(PublicShare.self, request("GET", "/v1/share/p/\(theirs.id)")).status, .ready)
        let audio = request("GET", "/v1/share/p/\(theirs.id)/audio")
        XCTAssertEqual(audio.status, 200)
        XCTAssertEqual(try ShareCrypto.open(audio.body, key: theirs.key, purpose: .audio), theirs.song)
        XCTAssertEqual(request("POST", "/v1/share/p/\(theirs.id)/events", json: ["type": "play_30s"]).status, 204)
        XCTAssertEqual(request("POST", "/v1/share/p/\(theirs.id)/reactions", json: ["emoji": "🔥"]).status, 204)
        XCTAssertEqual(try decode(ShareList.self, request("GET", "/v1/share/shares", secret: otherSecret)).shares.count, 1)

        // Extending would keep another person's song on the server past the date it was made with.
        let extend = request("PATCH", "/v1/share/shares/\(theirs.id)", json: ["extendBySeconds": 86400], secret: otherSecret)
        XCTAssertEqual(extend.status, 503)
        XCTAssertEqual(code(extend), "share_disabled")
        XCTAssertEqual(try service.store.share(id: theirs.id)?.expiresAt, expiry, "the expiry did not move")

        XCTAssertEqual(request("DELETE", "/v1/share/shares/\(theirs.id)", secret: otherSecret).status, 204)
        XCTAssertEqual(code(request("GET", "/v1/share/p/\(theirs.id)/audio")), "expired")
    }

    func testARefusedCreateWritesNoAddressDown() throws {
        service = try allowlistedService([ownerSharerID])
        let address = "203.0.113.78"
        let sealed = try ShareCrypto.seal(Data(count: 5000), key: ShareCrypto.newKey(), purpose: .audio)
        for _ in 0 ..< 3 {
            XCTAssertEqual(code(request("POST", "/v1/share/shares", json: createBody(sealed), secret: otherSecret, ip: address)),
                           "share_disabled")
        }
        try service.store.database.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path) {
            guard let bytes = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
            XCTAssertNil(bytes.range(of: Data(address.utf8)), "\(name) contains the client address")
        }
    }

    func testReactionPushRegistrationOutsideTheListIsUnavailableAndOptOutStillWorks() throws {
        let device = "/v1/share/owner/push-devices/22222222-2222-2222-2222-222222222222"
        let body = ["token": Data("synthetic-token".utf8).base64EncodedString(), "topic": "io.tonebox.baton.tests",
                    "environment": "sandbox", "proof": Data("synthetic-proof".utf8).base64EncodedString()]
        service = try allowlistedService(nil, push: true)
        try makeReadyShare()
        try makeReadyShare(secret: otherSecret)
        service = try allowlistedService([ownerSharerID], push: true)
        let refused = request("PUT", device, json: body, secret: otherSecret)
        XCTAssertEqual(refused.status, 503)
        XCTAssertEqual(code(refused), "push_disabled")
        XCTAssertEqual(request("DELETE", device, secret: otherSecret).status, 204)
        XCTAssertEqual(request("PUT", device, json: body, secret: secret).status, 200)
    }

    func testPrivateContactEnrollmentOutsideTheListIsPausedAndItsOtherPurposesAnswer() throws {
        let theirs = try makeReadyShare(secret: otherSecret)
        let mine = try makeReadyShare()
        service = try allowlistedService([ownerSharerID]) {
            $0.contactBridge = try ShareContactConfiguration(readerDigest: String(repeating: "a", count: 64))
        }
        let path = "/v1/share/contact/authorization"
        let refused = request("POST", path, json: ["purpose": "enroll", "include": [theirs.id]], secret: otherSecret)
        XCTAssertEqual(refused.status, 503)
        XCTAssertEqual(code(refused), "share_disabled")
        for purpose in ["withdraw", "status"] {
            XCTAssertEqual(request("POST", path, json: ["purpose": purpose, "include": [String]()], secret: otherSecret).status,
                           200, purpose)
        }
        XCTAssertEqual(request("POST", path, json: ["purpose": "enroll", "include": [mine.id]], secret: secret).status, 200)
    }
}

extension ShareCollectionServiceTests {
    func testBookAlbumPlaylistAndMixtapeCreationAreLimitedToTheList() throws {
        let ownerID = ShareHash.sharerID(secret: owner)
        service = try reopen { $0.allowedSharers = [ownerID] }
        for kind in [nil, ShareCollectionKind.album, .playlist] {
            let link = try prepared(kind)
            let refused = send("POST", "/v1/share/books", body: link.requestBody, token: other)
            XCTAssertEqual(refused.status, 503, "\(String(describing: kind))")
            XCTAssertEqual(code(refused), "share_disabled", "\(String(describing: kind))")
            _ = try ready(link)
        }
        let mixtape = send("POST", "/v1/share/mixtapes", body: Data("{}".utf8), token: other)
        XCTAssertEqual(mixtape.status, 503)
        XCTAssertEqual(code(mixtape), "share_disabled")
        XCTAssertEqual(code(send("POST", "/v1/share/mixtapes", body: Data("{}".utf8), token: owner)), "invalid",
                       "the owner passes the list and reaches the body check")
    }

    func testABookMadeBeforeTheListKeepsPlayingAndItsSharerCanRevokeButNotExtend() throws {
        let link = try prepared(.album)
        let created = try create(link, token: other)
        try uploadAll(link, created, token: other)
        XCTAssertEqual(send("POST", "/v1/share/books/\(created.id)/finalize", token: other).status, 200)
        service = try reopen { $0.allowedSharers = [ShareHash.sharerID(secret: self.owner)] }
        XCTAssertEqual(send("GET", "/b/\(created.id)").status, 200)
        _ = try session(created.id)
        let extend = send("PATCH", "/v1/share/books/\(created.id)", body: Data(#"{"extendBySeconds":3600}"#.utf8), token: other)
        XCTAssertEqual(code(extend), "share_disabled")
        XCTAssertEqual(send("DELETE", "/v1/share/books/\(created.id)", token: other).status, 204)
    }
}
