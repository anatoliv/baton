import BatonSubsonicKit
import XCTest
@testable import BatonPlaybackKit

/// "Authorize in browser…" must either open Last.fm's approval page or say why it could not.
///
/// On the Mac the button did nothing at all. Only the iPhone app ever installed
/// `openExternalURL`, so the Mac got a token and handed the page to a no-op, and every other
/// failure (a refused key, no network) was a silent `return` too.
@MainActor
final class LastFMAuthTests: XCTestCase {
    private var opened: [URL] = []
    private var savedOpener: (@Sendable (URL) -> Void)?

    override func setUp() async throws {
        try await super.setUp()
        NavidromeKeychain.inMemoryStore = [:]
        UserDefaults.standard.removeObject(forKey: MusicLastFM.keyKey)
        savedOpener = MusicLastFM.openExternalURL
        LastFMStub.reply = (200, Data())
    }

    override func tearDown() async throws {
        MusicLastFM.openExternalURL = savedOpener
        NavidromeKeychain.inMemoryStore = nil
        UserDefaults.standard.removeObject(forKey: MusicLastFM.keyKey)
        try await super.tearDown()
    }

    private func makeLastFM() -> MusicLastFM {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LastFMStub.self]
        let lastfm = MusicLastFM(session: URLSession(configuration: configuration))
        lastfm.apiKey = "KEY"
        lastfm.apiSecret = "SECRET"
        return lastfm
    }

    private func recordOpens() {
        let box = OpenedBox()
        MusicLastFM.openExternalURL = { url in box.append(url) }
        recorder = box
    }
    private var recorder: OpenedBox?

    func testATokenOpensTheApprovalPageForThatToken() async {
        LastFMStub.reply = (200, Data(#"{"token":"TOK123"}"#.utf8))
        recordOpens()
        let lastfm = makeLastFM()

        await lastfm.beginAuth()

        XCTAssertEqual(recorder?.urls.map(\.absoluteString),
                       ["https://www.last.fm/api/auth/?api_key=KEY&token=TOK123"])
        XCTAssertEqual(lastfm.pendingToken, "TOK123")
        XCTAssertNil(lastfm.authProblem)
    }

    func testNoBrowserOpenerSaysSoInsteadOfDoingNothing() async {
        LastFMStub.reply = (200, Data(#"{"token":"TOK123"}"#.utf8))
        MusicLastFM.openExternalURL = nil
        let lastfm = makeLastFM()

        await lastfm.beginAuth()

        XCTAssertNotNil(lastfm.authProblem)
        XCTAssertNil(lastfm.pendingToken, "a token nobody can approve is not pending")
    }

    func testARefusedKeyShowsLastFMsReason() async {
        LastFMStub.reply = (403, Data(#"{"error":10,"message":"Invalid API key - You must be granted a valid key by last.fm"}"#.utf8))
        recordOpens()
        let lastfm = makeLastFM()

        await lastfm.beginAuth()

        XCTAssertEqual(recorder?.urls, [])
        XCTAssertTrue(lastfm.authProblem?.contains("Invalid API key") == true, lastfm.authProblem ?? "nil")
    }

    func testFinishingBeforeApprovingSaysSo() async {
        LastFMStub.reply = (200, Data(#"{"token":"TOK123"}"#.utf8))
        recordOpens()
        let lastfm = makeLastFM()
        await lastfm.beginAuth()

        LastFMStub.reply = (200, Data(#"{"error":14,"message":"Unauthorized Token - This token has not been authorized"}"#.utf8))
        await lastfm.completeAuth()

        XCTAssertFalse(lastfm.isConnected)
        XCTAssertEqual(lastfm.pendingToken, "TOK123", "the same token still works once it is approved")
        XCTAssertTrue(lastfm.authProblem?.contains("not been authorized") == true, lastfm.authProblem ?? "nil")
    }

    func testApprovedTokenConnects() async {
        LastFMStub.reply = (200, Data(#"{"token":"TOK123"}"#.utf8))
        recordOpens()
        let lastfm = makeLastFM()
        await lastfm.beginAuth()

        LastFMStub.reply = (200, Data(#"{"session":{"name":"someone","key":"SK1","subscriber":0}}"#.utf8))
        await lastfm.completeAuth()

        XCTAssertTrue(lastfm.isConnected)
        XCTAssertNil(lastfm.pendingToken)
        XCTAssertNil(lastfm.authProblem)
    }
}

private final class OpenedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []
    var urls: [URL] { lock.withLock { storage } }
    func append(_ url: URL) { lock.withLock { storage.append(url) } }
}

private final class LastFMStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var reply: (status: Int, body: Data) = (200, Data())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
