import BatonAPNs
import BatonDocuments
import BatonMCPProtocol
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BatonGatewayCore

// The book-ready push (specs/book-ready-push.md): registration through the real
// `Router`, the chapter-1 trigger, what reaches Apple, and what each APNs answer does. Apple is
// never contacted: a scripted sender or a scripted `APNsTransport` stands in for it, and the
// signing key is generated per test.

/// A sender that records each message and answers from a script (the last answer repeats).
private final class ScriptedSender: BookPushSending, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [APNsOutcome]
    private var _sent: [BookPushMessage] = []
    init(_ answers: [APNsOutcome] = [.accepted]) { self.answers = answers }
    var sent: [BookPushMessage] { lock.withLock { _sent } }
    func send(_ message: BookPushMessage) async -> APNsOutcome {
        lock.withLock {
            _sent.append(message)
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }
}

/// An APNs transport that records the request and answers as told.
private final class ScriptedTransport: APNsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    let answer: @Sendable (URLRequest) -> APNsResponse
    init(_ answer: @escaping @Sendable (URLRequest) -> APNsResponse) { self.answer = answer }
    var requests: [URLRequest] { lock.withLock { _requests } }
    func perform(_ request: URLRequest, timeout: TimeInterval) async throws -> APNsResponse {
        lock.withLock { _requests.append(request) }
        return answer(request)
    }
}

/// The push's clock, moved by the tests.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { _now } }
    func advance(_ seconds: TimeInterval) { lock.withLock { _now = _now.addingTimeInterval(seconds) } }
}

private final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Double] = []
    func add(_ seconds: Double) { lock.withLock { _all.append(seconds) } }
    var all: [Double] { lock.withLock { _all } }
}

private func pushDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("book-push-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let phone = "11111111-2222-3333-4444-555555555555"
private let otherPhone = "66666666-7777-8888-9999-AAAAAAAAAAAA"
private let tokenHex = String(repeating: "ab", count: 32)
private let jobID = String(repeating: "c", count: 64)

final class BookPushTests: XCTestCase {
    private let token = "correct-horse"

    private func request(_ method: String, _ path: String, json: [String: Any]? = nil,
                         token: String? = "correct-horse") -> HTTPRequestMessage {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        let body = json.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return HTTPRequestMessage(method: method, path: path, query: [:], headers: headers, body: body)
    }

    private func status(_ data: Data) -> String {
        String(data: data.prefix(64), encoding: .utf8)?.components(separatedBy: "\r\n").first?
            .replacingOccurrences(of: "HTTP/1.1 ", with: "") ?? ""
    }

    private func push(_ dir: URL, sender: (any BookPushSending)?, waits: Waits = Waits(),
                      log: LogLines = LogLines(), clock: TestClock = TestClock(),
                      jobExists: @escaping @Sendable (String) -> Bool = { _ in true }) -> BookPush {
        BookPush(store: BookPushStore(directory: dir, log: { log.append($0) }), sender: sender,
                 sleep: { waits.add($0) }, log: { log.append($0) }, clock: { clock.now }, jobExists: jobExists)
    }

    /// Until `sender` has sent `count`, or a second has passed: a registration sends from a task.
    @MainActor
    private func waitForSends(_ sender: ScriptedSender, _ count: Int) async throws {
        for _ in 0..<100 where sender.sent.count < count { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 30_000_000)
    }

    // MARK: Registration

    @MainActor
    func testRegistrationNeedsTheGatewayBearer() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let push = push(dir, sender: ScriptedSender())
        let router = Router(token: token, routes: push.routes())
        let body: [String: Any] = ["token": tokenHex, "environment": "production"]

        let none = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)", json: body, token: nil))
        XCTAssertEqual(status(none), "401 Unauthorized")
        let wrong = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)", json: body, token: "nope"))
        XCTAssertEqual(status(wrong), "401 Unauthorized")
        let delete = await router.dispatch(request("DELETE", "/v1/push/devices/\(phone)", token: nil))
        XCTAssertEqual(status(delete), "401 Unauthorized")
        XCTAssertTrue(push.store.devices.isEmpty, "nothing is stored without the bearer")
    }

    @MainActor
    func testADeviceIsRegisteredReplacedMovedAndDeleted() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = LogLines()
        let push = push(dir, sender: ScriptedSender(), log: log)
        let router = Router(token: token, routes: push.routes())

        let first = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                                  json: ["token": tokenHex.uppercased(), "environment": "production"]))
        XCTAssertEqual(status(first), "200 OK")
        XCTAssertEqual(push.store.device(phone)?.token, tokenHex, "kept as lower-case hex")
        XCTAssertEqual(push.store.device(phone)?.environment, .production)

        let replaced = String(repeating: "cd", count: 32)
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": replaced, "environment": "production"]))
        XCTAssertEqual(push.store.devices.count, 1)
        XCTAssertEqual(push.store.device(phone)?.token, replaced)

        // The same token under another install moves there: one phone, one registration.
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(otherPhone)",
                                          json: ["token": replaced, "environment": "production"]))
        XCTAssertNil(push.store.device(phone))
        XCTAssertNotNil(push.store.device(otherPhone))

        push.store.watch(jobID: jobID, deviceID: otherPhone)
        let gone = await router.dispatch(request("DELETE", "/v1/push/devices/\(otherPhone)"))
        XCTAssertEqual(status(gone), "200 OK")
        XCTAssertTrue(push.store.devices.isEmpty)
        XCTAssertNil(push.store.watch(for: jobID), "its watches go with it")
        let again = await router.dispatch(request("DELETE", "/v1/push/devices/\(otherPhone)"))
        XCTAssertEqual(status(again), "200 OK", "deleting an unknown device is not an error")

        // Survives a restart, and the file is the owner's alone.
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        XCTAssertEqual(BookPushStore(directory: dir).device(phone)?.token, tokenHex)
        let attributes = try FileManager.default.attributesOfItem(atPath: BookPushStore(directory: dir).fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // No raw token in any log line.
        XCTAssertFalse(log.all.isEmpty)
        for line in log.all {
            XCTAssertFalse(line.contains(tokenHex) || line.contains(replaced), line)
        }
    }

    @MainActor
    func testABadRegistrationIsRefused() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let push = push(dir, sender: ScriptedSender())
        let router = Router(token: token, routes: push.routes())
        for (path, body) in [
            ("/v1/push/devices/not-a-uuid", ["token": tokenHex, "environment": "production"]),
            ("/v1/push/devices/\(phone)", ["token": "zz", "environment": "production"]),
            ("/v1/push/devices/\(phone)", ["token": tokenHex, "environment": "staging"]),
            ("/v1/push/devices/\(phone)", ["environment": "production"]),
        ] {
            let answer = await router.dispatch(request("PUT", path, json: body))
            XCTAssertEqual(status(answer), "400 Bad Request", path)
        }
        XCTAssertTrue(push.store.devices.isEmpty)
    }

    @MainActor
    func testASandboxTokenIsQuietlyUnavailableWithAProductionKey() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let push = push(dir, sender: ScriptedSender())   // the Baton key is production only
        let router = Router(token: token, routes: push.routes())
        let answer = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                                   json: ["token": tokenHex, "environment": "sandbox"]))
        XCTAssertEqual(status(answer), "503 Service Unavailable", "a development build: push unavailable, not an error")
        XCTAssertTrue(push.store.devices.isEmpty, "a token the key cannot reach is not kept")
    }

    @MainActor
    func testWithoutAKeyRegistrationIsRefusedButDeleteStillWorks() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A device stored while push was on, then the key went away.
        try BookPushStore(directory: dir).register(deviceID: phone, token: tokenHex, environment: .production)
        let push = push(dir, sender: nil)
        XCTAssertFalse(push.isOn)
        let router = Router(token: token, routes: push.routes())
        let put = await router.dispatch(request("PUT", "/v1/push/devices/\(otherPhone)",
                                                json: ["token": tokenHex, "environment": "production"]))
        XCTAssertEqual(status(put), "503 Service Unavailable")
        XCTAssertNil(push.store.device(otherPhone), "no token is kept for a push that cannot happen")
        let delete = await router.dispatch(request("DELETE", "/v1/push/devices/\(phone)"))
        XCTAssertEqual(status(delete), "200 OK")
        XCTAssertTrue(push.store.devices.isEmpty)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)   // and nothing is sent
    }

    // MARK: The trigger

    func testChapterOneOfAWatchedBookIsPushedOnceAndNothingElseIs() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let clock = TestClock()
        let push = push(dir, sender: sender, clock: clock)
        try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
        push.store.watch(jobID: jobID, deviceID: phone)

        await push.chapterReady(jobID: jobID, chapterIndex: 1)
        XCTAssertTrue(sender.sent.isEmpty, "chapter 2 is not announced")
        await push.chapterReady(jobID: String(repeating: "d", count: 64), chapterIndex: 0)
        XCTAssertTrue(sender.sent.isEmpty, "a book nobody asked about is not announced")

        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertEqual(sender.sent.count, 1)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)   // Download Again, a requeue
        XCTAssertEqual(sender.sent.count, 1, "once per book")
        XCTAssertNil(BookPushStore(directory: dir).watch(for: jobID), "the watch is used up, across a restart too")

        let message = try XCTUnwrap(sender.sent.first)
        XCTAssertEqual(message.token, Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(message.environment, .production)
        let reference = BookPush.reference(deviceID: phone, jobID: jobID)
        XCTAssertEqual(reference.count, 32)
        XCTAssertNotEqual(reference, BookPush.reference(deviceID: otherPhone, jobID: jobID),
                          "the reference needs the device id, which Apple never sees")
        XCTAssertEqual(message.collapseID, "book-" + reference)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: message.payload) as? [String: Any])
        let aps = try XCTUnwrap(json["aps"] as? [String: Any])
        let alert = try XCTUnwrap(aps["alert"] as? [String: Any])
        XCTAssertEqual(alert["title"] as? String, "Chapter 1 is ready")
        XCTAssertEqual(aps["content-available"] as? Int, 1)
        // Field by field: Linux reads JSON numbers as NSNumber, which an AnyHashable of 1 is not.
        let baton = try XCTUnwrap(json["baton"] as? [String: Any])
        XCTAssertEqual(Set(baton.keys), ["v", "route", "ref"])
        XCTAssertEqual((baton["v"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual(baton["route"] as? String, "books")
        XCTAssertEqual(baton["ref"] as? String, reference)
        // The vector the phone's `BookPushRegistration.reference` is tested against.
        XCTAssertEqual(reference, "955fb104af34a086efc1f36687d6018d")
        XCTAssertEqual(message.expiration.timeIntervalSince(clock.now), 3600, accuracy: 1, "Apple keeps trying for an hour")
    }

    // MARK: APNs answers

    func testABadOrUnregisteredTokenDropsTheDevice() async throws {
        for answer in [APNsOutcome.invalidToken, .inactive(timestampMilliseconds: Int64(Date().timeIntervalSince1970 * 1000) + 60_000)] {
            let dir = pushDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let sender = ScriptedSender([answer])
            let push = push(dir, sender: sender)
            try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
            push.store.watch(jobID: jobID, deviceID: phone)
            await push.chapterReady(jobID: jobID, chapterIndex: 0)
            XCTAssertEqual(sender.sent.count, 1, "\(answer) is not retried")
            XCTAssertNil(push.store.device(phone), "\(answer) drops the token")
            XCTAssertNil(push.store.watch(for: jobID))
        }
    }

    func testAnUnregisteredAnswerOlderThanTheRegistrationKeepsIt() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender([.inactive(timestampMilliseconds: 1_000)])
        let push = push(dir, sender: sender)
        try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
        push.store.watch(jobID: jobID, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertNotNil(push.store.device(phone), "a registration newer than Apple's answer stays")
    }

    func testRetriesAreBoundedAndWaitsCapped() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender([.retry(delayMilliseconds: 60_000), .retry(delayMilliseconds: 900_000)])
        let waits = Waits()
        let push = push(dir, sender: sender, waits: waits)
        try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
        push.store.watch(jobID: jobID, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertEqual(sender.sent.count, 3, "three attempts in all")
        XCTAssertEqual(waits.all, [60, 300], "waits between attempts, capped at five minutes")
        XCTAssertNotNil(push.store.device(phone), "a busy Apple is not a bad token")
        XCTAssertNil(push.store.watch(for: jobID), "given up: the watch is used, the phone's refresh finds the chapter")
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertEqual(sender.sent.count, 3, "and a later chapter-1 event does not try again")

        // A retry that then succeeds.
        let later = ScriptedSender([.retry(delayMilliseconds: 60_000), .accepted])
        let second = self.push(dir, sender: later)
        second.store.watch(jobID: jobID, deviceID: phone)
        await second.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertEqual(later.sent.count, 2)
        XCTAssertNil(second.store.watch(for: jobID))
    }

    func testACredentialErrorPausesBookPush() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender([.providerPaused])
        let log = LogLines()
        let push = push(dir, sender: sender, log: log)
        try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
        push.store.watch(jobID: jobID, deviceID: phone)
        let second = String(repeating: "e", count: 64)
        push.store.watch(jobID: second, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        await push.chapterReady(jobID: second, chapterIndex: 0)
        XCTAssertEqual(sender.sent.count, 1, "paused until the gateway restarts")
        XCTAssertNil(push.store.watch(for: second), "a paused push uses its watch rather than keeping it armed")
        XCTAssertNotNil(push.store.device(phone), "a credential error is not the device's fault")
        XCTAssertEqual(log.all.filter { $0.contains("paused") }.count, 1)
    }

    // MARK: The APNs request

    func testTheSenderAsksAppleCorrectlyAndTrustsOnlyAnAuthenticAnswer() async throws {
        let credentials = BookPushCredentials(keyID: "ABCDE12345", teamID: "TEAM123456", topic: "io.tonebox.baton",
                                              environment: .production, pem: P256.Signing.PrivateKey().pemRepresentation)
        let echo = ScriptedTransport { request in
            APNsResponse(status: 200, body: Data(), negotiatedHTTP2: false,
                         apnsID: request.value(forHTTPHeaderField: "apns-id")?.uppercased())
        }
        let sender = try APNsBookPushSender(credentials: credentials, transport: echo)
        let payload = BookPush.payload(reference: String(repeating: "f", count: 32))
        let message = BookPushMessage(token: Data([0x01, 0xAB]), environment: .production, payload: payload,
                                      collapseID: "book-ref", expiration: Date(timeIntervalSince1970: 2_000_000_000))
        let accepted = await sender.send(message)
        XCTAssertEqual(accepted, .accepted, "an answer echoing the request's own apns-id is Apple's")

        let request = try XCTUnwrap(echo.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.push.apple.com/3/device/01ab")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, payload)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-topic"), "io.tonebox.baton")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-push-type"), "alert")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-priority"), "10")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-collapse-id"), "book-ref")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-expiration"), "2000000000")
        XCTAssertTrue(request.value(forHTTPHeaderField: "authorization")?.hasPrefix("bearer ey") == true)

        // A message for the other environment is not sent with this key at all.
        let sandbox = BookPushMessage(token: Data([0x02]), environment: .sandbox, payload: payload,
                                      collapseID: "book-ref", expiration: Date(timeIntervalSinceNow: 3600))
        let unreachable = await sender.send(sandbox)
        XCTAssertEqual(unreachable, .discarded)
        XCTAssertEqual(echo.requests.count, 1)
        var sandboxKey = credentials
        sandboxKey.environment = .sandbox
        _ = await (try APNsBookPushSender(credentials: sandboxKey, transport: echo)).send(sandbox)
        XCTAssertEqual(echo.requests.last?.url?.host, "api.sandbox.push.apple.com")

        // Neither h2 nor the echo: not provably Apple's, so not believed, whatever it says.
        let stranger = ScriptedTransport { _ in APNsResponse(status: 200, body: Data(), negotiatedHTTP2: false, apnsID: nil) }
        let doubtful = await (try APNsBookPushSender(credentials: credentials, transport: stranger)).send(message)
        XCTAssertEqual(doubtful, .retry(delayMilliseconds: 900_000))
        let wrongEcho = ScriptedTransport { _ in
            APNsResponse(status: 200, body: Data(), negotiatedHTTP2: false, apnsID: UUID().uuidString)
        }
        let mismatched = await (try APNsBookPushSender(credentials: credentials, transport: wrongEcho)).send(message)
        XCTAssertEqual(mismatched, .retry(delayMilliseconds: 900_000))

        // h2 metrics (Apple platforms) are enough, and Apple's reasons are read as the share service reads them.
        let bad = ScriptedTransport { _ in
            APNsResponse(status: 400, body: Data(#"{"reason":"BadDeviceToken"}"#.utf8), negotiatedHTTP2: true)
        }
        let refused = await (try APNsBookPushSender(credentials: credentials, transport: bad)).send(message)
        XCTAssertEqual(refused, .invalidToken)
    }

    func testABrokenKeyIsRefusedAtStart() {
        XCTAssertThrowsError(try APNsBookPushSender(
            credentials: BookPushCredentials(keyID: "ABCDE12345", teamID: "TEAM123456", topic: "io.tonebox.baton",
                                             environment: .production, pem: "not a key"),
            transport: ScriptedTransport { _ in APNsResponse(status: 200, body: Data(), negotiatedHTTP2: true) }))
        XCTAssertThrowsError(try APNsBookPushSender(
            credentials: BookPushCredentials(keyID: "short", teamID: "TEAM123456", topic: "io.tonebox.baton",
                                             environment: .production, pem: P256.Signing.PrivateKey().pemRepresentation),
            transport: ScriptedTransport { _ in APNsResponse(status: 200, body: Data(), negotiatedHTTP2: true) }))
    }

    // MARK: Configuration

    func testTheSettingsArePlainAndTheKeyComesFromAnOwnerOnlyFile() throws {
        XCTAssertEqual(BookPushConfig.load([:]), .off(problem: nil), "nothing set: off, quietly")

        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pem = P256.Signing.PrivateKey().pemRepresentation
        let keyFile = dir.appendingPathComponent("apns-key.p8")
        try Data(pem.utf8).write(to: keyFile)
        var env = ["BATON_APNS_KEY_FILE": keyFile.path, "BATON_APNS_KEY_ID": "ABCDE12345",
                   "BATON_APNS_TEAM_ID": "TEAM123456"]

        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: keyFile.path)
        guard case let .off(problem?) = BookPushConfig.load(env) else { return XCTFail("a key others can read is used") }
        XCTAssertTrue(problem.contains("chmod 600"), problem)
        XCTAssertFalse(problem.contains("BEGIN"), "a problem never quotes the key")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        // Topic and environment default to the Baton key's: io.tonebox.baton, production.
        XCTAssertEqual(BookPushConfig.load(env), .on(BookPushCredentials(
            keyID: "ABCDE12345", teamID: "TEAM123456", topic: "io.tonebox.baton", environment: .production, pem: pem)))
        env["BATON_APNS_ENVIRONMENT"] = "sandbox"
        env["BATON_APNS_TOPIC"] = "io.tonebox.baton"
        guard case let .on(sandbox) = BookPushConfig.load(env) else { return XCTFail("sandbox is a setting") }
        XCTAssertEqual(sandbox.environment, .sandbox)

        for (name, value) in [("BATON_APNS_KEY_ID", "short"), ("BATON_APNS_TEAM_ID", ""),
                              ("BATON_APNS_ENVIRONMENT", "staging"), ("BATON_APNS_TOPIC", "not a topic!")] {
            var broken = env
            broken[name] = value
            guard case .off(_?) = BookPushConfig.load(broken) else { return XCTFail("\(name)=\(value) is refused with a reason") }
        }
        var noKey = env
        noKey["BATON_APNS_KEY_FILE"] = dir.appendingPathComponent("missing.p8").path
        guard case .off(_?) = BookPushConfig.load(noKey) else { return XCTFail("a missing key file is said") }
        XCTAssertFalse(String(describing: BookPushCredentials(keyID: "ABCDE12345", teamID: "TEAM123456",
                                                              topic: "io.tonebox.baton", environment: .production, pem: pem))
            .contains("BEGIN"), "credentials never print their key")
    }

    // MARK: When the token and chapter 1 arrive in either order (review A4B264C1)

    @MainActor
    func testATokenAfterSubmissionButBeforeChapterOnePushes() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let push = push(dir, sender: sender)
        let router = Router(token: token, routes: push.routes())
        push.store.watch(jobID: jobID, deviceID: phone)
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        try await waitForSends(sender, 1)
        XCTAssertTrue(sender.sent.isEmpty, "nothing to say before chapter 1")
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        XCTAssertEqual(sender.sent.count, 1)
    }

    @MainActor
    func testATokenAfterChapterOneWithinTheHourPushesOnce() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let clock = TestClock()
        let push = push(dir, sender: sender, clock: clock)
        let router = Router(token: token, routes: push.routes())
        push.store.watch(jobID: jobID, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)   // the phone has no token yet
        XCTAssertTrue(sender.sent.isEmpty)

        clock.advance(30 * 60)
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        try await waitForSends(sender, 1)
        XCTAssertEqual(sender.sent.count, 1, "the first book is told once its token arrives")

        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": String(repeating: "cd", count: 32), "environment": "production"]))
        await push.chapterReady(jobID: jobID, chapterIndex: 0)
        try await waitForSends(sender, 2)
        XCTAssertEqual(sender.sent.count, 1, "and only once")
        XCTAssertNil(push.store.watch(for: jobID))
    }

    @MainActor
    func testATokenAfterTheHourSendsNothing() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let clock = TestClock()
        let push = push(dir, sender: sender, clock: clock)
        let router = Router(token: token, routes: push.routes())
        push.store.watch(jobID: jobID, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)

        clock.advance(61 * 60)
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        await push.chapterReady(jobID: jobID, chapterIndex: 0)   // a requeue, Download Again
        try await waitForSends(sender, 1)
        XCTAssertTrue(sender.sent.isEmpty, "an hour late, the phone's own refresh has said it")
        XCTAssertNil(push.store.watch(for: jobID))
    }

    @MainActor
    func testABookDeletedWhileItsPushWaitsIsNotPushed() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let push = push(dir.appendingPathComponent("push"), sender: sender)
        let store = BookStore(directory: dir.appendingPathComponent("books"))
        let routes = BookRoutes(renderer: nil, store: store, synthesizer: nil, unavailableReason: "test", push: push)
        let router = Router(token: token, routes: routes.routes())
        push.store.watch(jobID: jobID, deviceID: phone)
        await push.chapterReady(jobID: jobID, chapterIndex: 0)   // waiting for the token

        let deleted = await router.dispatch(request("DELETE", "/v1/books/\(jobID)"))
        XCTAssertEqual(status(deleted), "200 OK")
        XCTAssertNil(push.store.watch(for: jobID), "deleting the book deletes what waited on it")
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        try await waitForSends(sender, 1)
        XCTAssertTrue(sender.sent.isEmpty)
    }

    /// The reviewer's case: chapter 1 stored with no token, the book later removed by retention,
    /// the token registered, and Render Again bringing the book back under the same job id. Its
    /// chapter 1 is no news (spec decision 2), so nothing is pushed.
    @MainActor
    func testRenderAgainUnderTheSameJobIDIsNotPushed() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let store = BookStore(directory: dir.appendingPathComponent("books"))
        let push = push(dir.appendingPathComponent("push"), sender: sender, jobExists: { store.load($0) != nil })
        let renderer = BookRenderer(store: store, cacheDirectory: dir.appendingPathComponent("cache"),
                                    synthesizer: FakeSynthesizer(), muxer: CopyMuxer(),
                                    retry: .init(initialDelay: 0.01, maximumDelay: 0.02),
                                    chapterReady: { id, index in Task { await push.chapterReady(jobID: id, chapterIndex: index) } })
        let routes = BookRoutes(renderer: renderer, store: store, synthesizer: nil, unavailableReason: nil, push: push)
        let router = Router(token: token, routes: routes.routes())
        let book = pushBook(title: "A Small Room")
        let id = BookJob.id(for: book)

        func send(notify: String?) async -> Data {
            let staged = dir.appendingPathComponent("staged-\(UUID().uuidString)")
            try? book.encoded().write(to: staged)
            var headers = ["authorization": "Bearer \(token)"]
            if let notify { headers[BookPush.notifyHeader] = notify }
            return await routes.handleUpload(StreamingUpload.Request(method: "PUT", path: "/v1/books/\(id)",
                                                                     headers: headers, contentLength: 1), staged, token: token)
        }

        _ = await send(notify: phone)
        await renderer.waitUntilIdle()
        try await Task.sleep(nanoseconds: 50_000_000)
        store.remove(id)                                       // retention, not a DELETE
        _ = await router.dispatch(request("PUT", "/v1/push/devices/\(phone)",
                                          json: ["token": tokenHex, "environment": "production"]))
        _ = await send(notify: nil)                            // Render Again names no device
        await renderer.waitUntilIdle()
        try await waitForSends(sender, 1)
        XCTAssertTrue(sender.sent.isEmpty, "a book made again is not announced")
        XCTAssertNil(push.store.watch(for: id))
    }

    // MARK: End to end through the book routes and the renderer

    @MainActor
    func testABookSentWithItsDeviceIsPushedWhenTheRendererStoresChapterOne() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sender = ScriptedSender()
        let push = push(dir.appendingPathComponent("push"), sender: sender)
        try push.store.register(deviceID: phone, token: tokenHex, environment: .production)
        let store = BookStore(directory: dir.appendingPathComponent("books"))
        let synth = FakeSynthesizer()
        let renderer = BookRenderer(store: store, cacheDirectory: dir.appendingPathComponent("cache"),
                                    synthesizer: synth, muxer: CopyMuxer(), retry: .init(initialDelay: 0.01, maximumDelay: 0.02),
                                    chapterReady: { id, index in Task { await push.chapterReady(jobID: id, chapterIndex: index) } })
        let routes = BookRoutes(renderer: renderer, store: store, synthesizer: synth, unavailableReason: nil, push: push)

        func send(_ book: PreparedBook, notify: String?) async -> Data {
            let staged = dir.appendingPathComponent("staged-\(UUID().uuidString)")
            try? book.encoded().write(to: staged)
            var headers = ["authorization": "Bearer \(token)"]
            if let notify { headers[BookPush.notifyHeader] = notify }
            let request = StreamingUpload.Request(method: "PUT", path: "/v1/books/\(BookJob.id(for: book))",
                                                  headers: headers, contentLength: 1)
            return await routes.handleUpload(request, staged, token: token)
        }

        let mine = pushBook(title: "A Small Room")
        let sentMine = await send(mine, notify: phone)
        XCTAssertEqual(status(sentMine), "201 Created")
        let theirs = pushBook(title: "Another Room")
        let sentTheirs = await send(theirs, notify: nil)
        XCTAssertEqual(status(sentTheirs), "201 Created", "the Mac sends no device")
        await renderer.waitUntilIdle()
        for _ in 0..<100 where sender.sent.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(sender.sent.count, 1, "only the book this phone sent, and only its chapter 1")
        XCTAssertEqual(sender.sent.first?.collapseID, "book-" + BookPush.reference(deviceID: phone, jobID: BookJob.id(for: mine)))
        let text = String(decoding: try XCTUnwrap(sender.sent.first).payload, as: UTF8.self)
        XCTAssertFalse(text.contains("A Small Room") || text.contains(BookJob.id(for: mine)))
    }

    func testTheRendererTellsEachChapterOnceAfterItIsSavedReady() async throws {
        let dir = pushDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BookStore(directory: dir.appendingPathComponent("books"))
        let told = LogLines()
        let renderer = BookRenderer(store: store, cacheDirectory: dir.appendingPathComponent("cache"),
                                    synthesizer: FakeSynthesizer(), muxer: CopyMuxer(),
                                    retry: .init(initialDelay: 0.01, maximumDelay: 0.02),
                                    chapterReady: { id, index in
                                        let ready: Bool
                                        if case .ready = store.load(id)?.chapters[index] { ready = true } else { ready = false }
                                        told.append("\(index):\(ready)")
                                    })
        let book = pushBook(title: "A Small Room")
        _ = try await renderer.submit(book, id: BookJob.id(for: book))
        await renderer.waitUntilIdle()
        XCTAssertEqual(told.all, ["0:true", "1:true"])
    }
}

private func pushBook(title: String) -> PreparedBook {
    let doc = ImportedDocument(
        sourceSHA256: String(repeating: title == "A Small Room" ? "ab" : "cd", count: 32), sourceKind: .pdf,
        title: title, author: "A. N. Author",
        chapters: (0..<2).map { c in
            DocumentChapter(index: c, title: "Part \(c + 1)", paragraphs: [
                "Chapter \(c + 1) of \(title) opens on a small room, lit by nothing at all.",
            ], label: "\(c + 1)")
        })
    return DocumentSpeech.prepare(doc, voices: VoicePlan(narrator: "kokoro:bf_emma"))
}
