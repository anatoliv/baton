import XCTest
import BatonDocuments
import BatonSubsonicKit
@testable import BatonMobile

/// The phone's half of the book-ready push (specs/book-ready-push.md): the token
/// goes to its own Baton server once and again only when something changed, it is removed on
/// Disconnect, the first send of a book names this device, and a push already shown keeps the
/// once-per-book announcer quiet. The Baton server is a scripted transport; Apple is not involved.
@MainActor
final class BookPushRegistrationTests: XCTestCase {
    /// Every request the stand-in Baton server saw, and what it answers.
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _status = 200
        var requests: [URLRequest] { lock.withLock { _requests } }
        var status: Int {
            get { lock.withLock { _status } }
            set { lock.withLock { _status = newValue } }
        }
        func answer(_ request: URLRequest) -> (Data, HTTPURLResponse) {
            let status: Int = lock.withLock { _requests.append(request); return _status }
            var body = Data(#"{"ok":true}"#.utf8)
            if request.httpMethod == "PUT", request.url?.path.hasPrefix("/v1/books/") == true,
               let data = request.httpBody, let book = try? PreparedBook.decode(data) {
                body = (try? BookJSON.encoder.encode(BookJob(id: BookJob.id(for: book), book: book).summary)) ?? body
            }
            return (status == 200 ? body : Data(#"{"error":"push is not available"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!)
        }
    }

    private var defaults: UserDefaults!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var gatewayURL = URL(string: "http://gateway.test:8788")!
    private var configured = true

    override func setUp() {
        defaults = UserDefaults(suiteName: ThrowawayDefaults.name("book-push"))!
        permissionRequests = 0
    }

    private func client(_ server: Server) -> GatewayBookClient? {
        guard configured else { return nil }
        return GatewayBookClient(baseURL: gatewayURL, token: "t") { server.answer($0) }
    }

    /// How many times the registration asked iOS for notification permission.
    private var permissionRequests = 0

    private func registration(_ server: Server) -> BookPushRegistration {
        BookPushRegistration(defaults: defaults, client: { [unowned self] in self.client(server) },
                             now: { [unowned self] in self.now },
                             requestPermission: { [unowned self] in self.permissionRequests += 1 })
    }

    private func pushes(_ server: Server) -> [URLRequest] {
        server.requests.filter { $0.url?.path.hasPrefix("/v1/push/devices/") == true }
    }

    private let tokenA = Data([0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89])
    private let tokenB = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80])

    func testTheTokenGoesOnceAndAgainOnlyWhenSomethingChanged() async throws {
        let server = Server()
        let registration = registration(server)
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 1)
        let first = try XCTUnwrap(pushes(server).first)
        XCTAssertEqual(first.httpMethod, "PUT")
        XCTAssertEqual(first.url?.path, "/v1/push/devices/\(registration.deviceID)")
        XCTAssertEqual(first.value(forHTTPHeaderField: "Authorization"), "Bearer t", "behind the gateway's bearer")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(first.httpBody)) as? [String: String])
        XCTAssertEqual(body, ["token": "abcdef0123456789", "environment": "sandbox"], "a test build is a development build")

        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 1, "the same token to the same server is not sent again")

        await registration.didRegister(token: tokenB)
        XCTAssertEqual(pushes(server).count, 2, "a new token is")
        gatewayURL = URL(string: "http://other-gateway.test:8788")!
        await registration.didRegister(token: tokenB)
        XCTAssertEqual(pushes(server).count, 3, "and so is another Baton server")

        // The device id stays, and the token itself is never kept on the phone.
        XCTAssertEqual(registration.deviceID, BookPushRegistration(defaults: defaults, client: { nil }).deviceID)
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("baton.books.push") {
            XCTAssertFalse("\(defaults.object(forKey: key) ?? "")".contains("abcdef0123456789"), key)
        }
    }

    // MARK: Permission only after an accepted registration (O2)

    /// A Baton server without the developer's push key answers 503: no push can come, so
    /// nothing is asked, and chapter 1 arrives with the next refresh.
    func testAServerThatCannotPushIsNeverAskedToNotify() async {
        let server = Server()
        server.status = 503
        let registration = registration(server)
        await registration.bookSent()
        await registration.didRegister(token: tokenA)
        XCTAssertFalse(registration.isAccepted)
        XCTAssertEqual(permissionRequests, 0, "a prompt for a notification that can never come")
    }

    func testABookSentBeforeTheServerAcceptsIsAskedTheMomentItDoes() async {
        let server = Server()
        let registration = registration(server)
        await registration.bookSent()
        XCTAssertEqual(permissionRequests, 0, "nothing accepted yet")
        await registration.didRegister(token: tokenA)
        XCTAssertTrue(registration.isAccepted)
        XCTAssertEqual(permissionRequests, 1)
    }

    func testAnAcceptedServerIsAskedWhenTheFirstBookIsSentAndNotBefore() async {
        let server = Server()
        let registration = registration(server)
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(permissionRequests, 0, "no book sent: nothing to be told about")
        await registration.bookSent()
        XCTAssertEqual(permissionRequests, 1)
    }

    func testChangingToAServerWithoutPushCannotReuseEarlierAcceptance() async {
        let server = Server()
        let registration = registration(server)
        await registration.didRegister(token: tokenA)
        XCTAssertTrue(registration.isAccepted)
        gatewayURL = URL(string: "http://other-gateway.test:8788")!
        server.status = 503
        XCTAssertFalse(registration.isAccepted)
        await registration.bookSent()
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertFalse(registration.isAccepted)

        now = now.addingTimeInterval(86_401)
        server.status = 200
        await registration.didRegister(token: tokenA)
        XCTAssertTrue(registration.isAccepted)
        XCTAssertEqual(permissionRequests, 1, "only the current server's acceptance enables permission")
        configured = false
        XCTAssertFalse(registration.isAccepted)
    }

    func testWithoutABatonServerABookSentAsksNothing() async {
        configured = false
        let server = Server()
        let registration = registration(server)
        await registration.bookSent()
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(permissionRequests, 0)
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testWithoutABatonServerNothingIsSent() async {
        configured = false
        let server = Server()
        await registration(server).didRegister(token: tokenA)
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testAServerWithoutPushIsAskedAgainADayLater() async {
        let server = Server()
        server.status = 503
        let registration = registration(server)
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 1)
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 1, "quiet for a day")
        now = now.addingTimeInterval(86_400 + 1)
        server.status = 200
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 2, "then asked again")
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).count, 2, "and remembered once it answered")
    }

    func testDisconnectRemovesTheDeviceFromTheServerAndForgetsIt() async throws {
        let server = Server()
        let registration = registration(server)
        await registration.didRegister(token: tokenA)
        let device = registration.deviceID
        await registration.forget(client: client(server)).value
        let delete = try XCTUnwrap(pushes(server).last)
        XCTAssertEqual(delete.httpMethod, "DELETE")
        XCTAssertEqual(delete.url?.path, "/v1/push/devices/\(device)")
        XCTAssertNotEqual(registration.deviceID, device, "the next session is a new install to the server")
        await registration.didRegister(token: tokenA)
        XCTAssertEqual(pushes(server).filter { $0.httpMethod == "PUT" }.count, 2, "a reconnect registers afresh")
    }

    func testOnlyTheFirstSendOfABookNamesThisDevice() async throws {
        let server = Server()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("book-push-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clippings = ClippingStore(directory: root.appendingPathComponent("Clippings"),
                                      defaults: UserDefaults(suiteName: ThrowawayDefaults.name("book-push-clips"))!)
        let books = HomeServerBooks(directory: root.appendingPathComponent("Books"), clippings: clippings,
                                    gateway: { [unowned self] in self.client(server) })
        books.notifyDevice = { "11111111-2222-3333-4444-555555555555" }
        let book = DocumentSpeech.prepare(ImportedDocument(
            sourceSHA256: String(repeating: "ab", count: 32), sourceKind: .text, title: "Two Rooms", author: nil,
            chapters: [DocumentChapter(index: 0, title: "One", paragraphs: ["A small room, like the cell of a bee."], label: "1")]),
            voices: VoicePlan(narrator: "kokoro:bf_emma"))
        let id = try await books.submit(book)
        let sent = try XCTUnwrap(server.requests.last { $0.httpMethod == "PUT" })
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Baton-Notify-Device"), "11111111-2222-3333-4444-555555555555")

        _ = try await books.resubmit(jobID: id, as: book.inVoice("kokoro:af_heart"))
        let again = try XCTUnwrap(server.requests.last { $0.httpMethod == "PUT" })
        XCTAssertNil(again.value(forHTTPHeaderField: "X-Baton-Notify-Device"), "a book made again needs no announcement")
    }

    // MARK: Receiving

    func testABookPushIsRecognisedAndTiedToItsBookByTheReference() {
        let registration = registration(Server())
        let job = String(repeating: "c", count: 64)
        // The same vector the Baton server's `BookPush.reference` makes.
        XCTAssertEqual(BookPushRegistration.reference(deviceID: "11111111-2222-3333-4444-555555555555", jobID: job),
                       "955fb104af34a086efc1f36687d6018d")
        let reference = BookPushRegistration.reference(deviceID: registration.deviceID, jobID: job)
        let info: [AnyHashable: Any] = ["aps": ["alert": ["title": "Chapter 1 is ready"]],
                                        "baton": ["v": 1, "route": "books", "ref": reference]]
        XCTAssertEqual(BookPushRegistration.reference(in: info), reference)
        XCTAssertNil(ReactionPushNotifications.routeData(info), "not mistaken for a reaction")
        XCTAssertNil(BookPushRegistration.reference(in: ["baton": ["v": 1, "route": "shared-links", "shareID": "x"]]))
        XCTAssertNil(BookPushRegistration.reference(in: ["baton": ["v": 1, "route": "books", "ref": "not hex"]]))

        XCTAssertFalse(registration.wasPushed(jobID: job))
        registration.received(reference: reference)
        XCTAssertTrue(registration.wasPushed(jobID: job))
        XCTAssertFalse(registration.wasPushed(jobID: String(repeating: "d", count: 64)))
    }

    /// The local "Chapter 1 is ready" and the Baton server's alert carry one identifier, the
    /// alert's `apns-collapse-id` (`book-<ref>`), so whichever comes second replaces the first
    /// in Notification Centre instead of standing beside it (review A4B264C1).
    func testTheLocalAnnouncementSharesThePushAlertsIdentifier() {
        let device = "11111111-2222-3333-4444-555555555555"
        let job = String(repeating: "c", count: 64)
        let record = HomeServerBooks.Record(jobID: job, documentID: "doc", title: "Two Rooms", author: nil,
                                            chapterTitles: ["One"], chapterTexts: ["A small room."], createdAt: Date())
        let request = MobileDocuments.chapterReadyRequest(record, chapterIndex: 0, deviceID: device)
        XCTAssertEqual(request.identifier, "book-955fb104af34a086efc1f36687d6018d", "the gateway's collapse id for this book")
        XCTAssertEqual(request.content.title, "Chapter 1 is ready")
        XCTAssertEqual(request.content.body, "Two Rooms")
        XCTAssertEqual(MobileDocuments.chapterReadyRequest(record, chapterIndex: 2, deviceID: device).identifier,
                       "book-\(job)-2", "later chapters keep their own")
    }

    func testABookAlreadyAnnouncedByItsPushIsNotAnnouncedAgain() {
        var posted: [String] = []
        var pushed: Set<String> = ["job-pushed"]
        let announce = MobileDocuments.chapterReadyAnnouncer(isInForeground: { false },
                                                             alreadyPushed: { pushed.contains($0.jobID) },
                                                             post: { posted.append($0.jobID) })
        func record(_ id: String) -> HomeServerBooks.Record {
            HomeServerBooks.Record(jobID: id, documentID: "doc-\(id)", title: "Two Rooms", author: nil,
                                   chapterTitles: ["One"], chapterTexts: ["A small room."], createdAt: Date())
        }
        announce(record("job-pushed"))
        XCTAssertEqual(posted, [], "the push already said it")
        announce(record("job-quiet"))
        XCTAssertEqual(posted, ["job-quiet"], "without a push the announcer says it, as before")
        pushed.removeAll()
    }
}
