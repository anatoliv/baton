import BatonAPNs
import BatonMCPProtocol
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The book-ready push (specs/book-ready-push.md): when the renderer stores
// chapter 1 of a book a phone sent, that phone is told, so a locked phone says "Chapter 1 is
// ready" within about a minute. The phone's background refresh stays the fallback: everything
// here may be off, refused or failing, and the phone behaves as it did before.
//
//     PUT    /v1/push/devices/{uuid}   {"token": "<hex>", "environment": "production"|"sandbox"}
//     DELETE /v1/push/devices/{uuid}   forget the device and its watches
//
// Both behind the gateway's bearer, like every route but /health. A book submission names its
// device in `X-Baton-Notify-Device` to be watched (`BookRoutes.handleUpload`).

// MARK: - Configuration

/// The APNs settings. Not secret: the key ID, the team, the topic, the environment. Secret:
/// the key, which never travels in an environment variable or a log line.
public struct BookPushCredentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var keyID: String
    public var teamID: String
    public var topic: String
    public var environment: PushEnvironment
    public var pem: String
    public init(keyID: String, teamID: String, topic: String, environment: PushEnvironment, pem: String) {
        self.keyID = keyID; self.teamID = teamID; self.topic = topic; self.environment = environment; self.pem = pem
    }
    public var description: String { "BookPushCredentials(redacted)" }
    public var debugDescription: String { description }
}

/// From the environment:
///
///   BATON_APNS_KEY_FILE     the .p8 auth key, a file readable by its owner only (required)
///   BATON_APNS_KEY_ID       the key's ten-character ID (required)
///   BATON_APNS_TEAM_ID      the team's ten-character ID (required)
///   BATON_APNS_TOPIC        the app's bundle ID (default io.tonebox.baton)
///   BATON_APNS_ENVIRONMENT  production or sandbox (default production)
///
/// None of them set: off, quietly. Any of them wrong: off, and `problem` says which, in words
/// that never quote the key.
public enum BookPushConfig {
    public static let defaultTopic = "io.tonebox.baton"
    public enum Loaded: Equatable { case off(problem: String?), on(BookPushCredentials) }

    public static func load(_ env: [String: String],
                            readFile: (String) throws -> String = SpeechEngineConfig.readPrivateFile) -> Loaded {
        func value(_ name: String) -> String? {
            env[name]?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let names = ["BATON_APNS_KEY_FILE", "BATON_APNS_KEY_ID", "BATON_APNS_TEAM_ID",
                     "BATON_APNS_TOPIC", "BATON_APNS_ENVIRONMENT"]
        guard names.contains(where: { value($0)?.isEmpty == false }) else { return .off(problem: nil) }
        guard let path = value("BATON_APNS_KEY_FILE"), !path.isEmpty else {
            return .off(problem: "BATON_APNS_KEY_FILE is not set")
        }
        guard let keyID = value("BATON_APNS_KEY_ID"), APNsTokenSigner.isAppleID(keyID) else {
            return .off(problem: "BATON_APNS_KEY_ID is not a ten-character key ID")
        }
        guard let teamID = value("BATON_APNS_TEAM_ID"), APNsTokenSigner.isAppleID(teamID) else {
            return .off(problem: "BATON_APNS_TEAM_ID is not a ten-character team ID")
        }
        let topic = value("BATON_APNS_TOPIC").flatMap { $0.isEmpty ? nil : $0 } ?? defaultTopic
        guard topic.range(of: "^[A-Za-z0-9.-]{1,255}$", options: .regularExpression) != nil else {
            return .off(problem: "BATON_APNS_TOPIC is not a bundle ID")
        }
        let rawEnvironment = value("BATON_APNS_ENVIRONMENT").flatMap { $0.isEmpty ? nil : $0 } ?? "production"
        guard let environment = PushEnvironment(rawValue: rawEnvironment) else {
            return .off(problem: "BATON_APNS_ENVIRONMENT is neither production nor sandbox")
        }
        let pem: String
        do {
            pem = try readFile(path)
        } catch SpeechEngineConfig.KeyFileError.tooOpen(let mode) {
            return .off(problem: "BATON_APNS_KEY_FILE \(path) can be read by others (mode \(String(mode, radix: 8))); chmod 600 it")
        } catch {
            return .off(problem: "BATON_APNS_KEY_FILE \(path) could not be read")
        }
        guard (try? P256.Signing.PrivateKey(pemRepresentation: pem)) != nil else {
            return .off(problem: "BATON_APNS_KEY_FILE \(path) does not hold an APNs auth key")
        }
        return .on(BookPushCredentials(keyID: keyID, teamID: teamID, topic: topic, environment: environment, pem: pem))
    }
}

// MARK: - Storage

/// Devices and the books each is waiting on, in one small JSON file the owner alone can read,
/// in a directory only the owner can enter. Thread-safe; every change is written at once.
public final class BookPushStore: @unchecked Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var id: String
        public var token: String
        public var environment: PushEnvironment
        public var registeredAt: Date
    }
    /// A book waiting to be announced to a device. Armed until the book's chapter 1 is stored;
    /// then either used at once (the device has a token) or, with `readyAt` set, kept for at
    /// most `BookPush.pendingWindow` for the device's token to arrive.
    public struct Watch: Codable, Equatable, Sendable {
        public var jobID: String
        public var deviceID: String
        public var createdAt: Date
        public var readyAt: Date?
    }
    private struct Contents: Codable {
        var devices: [Device] = []
        var watches: [Watch] = []
    }
    public enum Failure: Error { case invalid }

    public static let maximumDevices = 16
    public static let maximumWatches = 200

    public let fileURL: URL
    private let directory: URL
    private let lock = NSLock()
    private var contents: Contents
    private let log: @Sendable (String) -> Void

    public init(directory: URL, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent("book-push.json")
        self.log = log
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        contents = (try? Data(contentsOf: fileURL)).flatMap { try? decoder.decode(Contents.self, from: $0) } ?? Contents()
    }

    public var devices: [Device] { lock.withLock { contents.devices } }
    public func device(_ id: String) -> Device? { lock.withLock { contents.devices.first { $0.id == id } } }
    public func watch(for jobID: String) -> Watch? { lock.withLock { contents.watches.first { $0.jobID == jobID } } }

    /// Store or replace a device's token. The same token under another device moves here: one
    /// phone has one registration. The oldest registration goes when the list is full.
    public func register(deviceID: String, token: String, environment: PushEnvironment, now: Date = Date()) throws {
        let token = token.lowercased()
        guard Self.isDeviceID(deviceID), Self.isToken(token) else { throw Failure.invalid }
        try lock.withLock {
            let moved = contents.devices.filter { $0.token == token && $0.id != deviceID }.map(\.id)
            contents.devices.removeAll { $0.id == deviceID || $0.token == token }
            contents.watches.removeAll { moved.contains($0.deviceID) }
            contents.devices.append(Device(id: deviceID, token: token, environment: environment, registeredAt: now))
            while contents.devices.count > Self.maximumDevices {
                let oldest = contents.devices.removeFirst()
                contents.watches.removeAll { $0.deviceID == oldest.id }
            }
            try save()
        }
        log("book push: device \(deviceID.prefix(8)) registered (token \(Self.fingerprint(token)), \(environment.rawValue))")
    }

    public func remove(deviceID: String) {
        let removed: Bool = lock.withLock {
            let before = contents.devices.count + contents.watches.count
            contents.devices.removeAll { $0.id == deviceID }
            contents.watches.removeAll { $0.deviceID == deviceID }
            guard contents.devices.count + contents.watches.count != before else { return false }
            try? save()
            return true
        }
        if removed { log("book push: device \(deviceID.prefix(8)) removed") }
    }

    /// Wait for `jobID`'s chapter 1 on behalf of `deviceID`. A newer submission of the same book
    /// replaces the older watch, armed afresh; the list keeps its newest entries.
    public func watch(jobID: String, deviceID: String, now: Date = Date()) {
        lock.withLock {
            contents.watches.removeAll { $0.jobID == jobID }
            contents.watches.append(Watch(jobID: jobID, deviceID: deviceID, createdAt: now, readyAt: nil))
            if contents.watches.count > Self.maximumWatches {
                contents.watches.removeFirst(contents.watches.count - Self.maximumWatches)
            }
            try? save()
        }
    }

    /// Chapter 1 is stored and the device has no token yet: keep the watch, from `now`.
    public func markPending(jobID: String, at now: Date) {
        lock.withLock {
            guard let index = contents.watches.firstIndex(where: { $0.jobID == jobID }) else { return }
            contents.watches[index].readyAt = now
            try? save()
        }
    }

    /// Used, withdrawn, or its book is gone.
    public func removeWatch(jobID: String) {
        lock.withLock {
            let before = contents.watches.count
            contents.watches.removeAll { $0.jobID == jobID }
            if contents.watches.count != before { try? save() }
        }
    }

    /// The device's pending announcements, removed as they are handed over.
    func takePending(deviceID: String) -> [Watch] {
        lock.withLock {
            let taken = contents.watches.filter { $0.deviceID == deviceID && $0.readyAt != nil }
            guard !taken.isEmpty else { return [] }
            contents.watches.removeAll { $0.deviceID == deviceID && $0.readyAt != nil }
            try? save()
            return taken
        }
    }

    func removeWatches(where shouldRemove: (Watch) -> Bool) {
        lock.withLock {
            let before = contents.watches.count
            contents.watches.removeAll(where: shouldRemove)
            if contents.watches.count != before { try? save() }
        }
    }

    /// Called with the lock held.
    private func save() throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(contents).write(to: fileURL, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    static func isDeviceID(_ value: String) -> Bool { UUID(uuidString: value) != nil && value.count == 36 }
    /// An APNs device token as hex: Apple says not to assume its length, so anything from 8 to
    /// 256 bytes is taken.
    static func isToken(_ value: String) -> Bool {
        (16 ... 512).contains(value.count) && value.count % 2 == 0 && value.allSatisfy(\.isHexDigit)
    }
    /// The first 12 hex of the token's SHA-256: enough to tell two tokens apart in a log.
    static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined().prefix(12).description
    }
}

// MARK: - Sending

public struct BookPushMessage: Sendable {
    public var token: Data
    public var environment: PushEnvironment
    public var payload: Data
    public var collapseID: String
    public var expiration: Date
    public init(token: Data, environment: PushEnvironment, payload: Data, collapseID: String, expiration: Date) {
        self.token = token; self.environment = environment; self.payload = payload
        self.collapseID = collapseID; self.expiration = expiration
    }
}

public protocol BookPushSending: Sendable {
    func send(_ message: BookPushMessage) async -> APNsOutcome
}

/// One request to APNs per message, signed with the provider token, over the shared transport.
/// An answer counts as Apple's when the transport saw HTTP/2 (Apple platforms) or the answer
/// echoes this request's own random `apns-id` (Linux, where corelibs reports no h2; APNs speaks
/// only HTTP/2 and TLS checks the host). Anything else is a retry, never a success.
public actor APNsBookPushSender: BookPushSending {
    private var signer: APNsTokenSigner
    private let topic: String
    private let environment: PushEnvironment
    private let transport: any APNsTransport
    private let clock: @Sendable () -> Date

    public init(credentials: BookPushCredentials, transport: any APNsTransport = URLSessionAPNsTransport(),
                clock: @escaping @Sendable () -> Date = { Date() }) throws {
        let key = try P256.Signing.PrivateKey(pemRepresentation: credentials.pem)
        self.signer = try APNsTokenSigner(key: key, keyID: credentials.keyID, teamID: credentials.teamID)
        self.topic = credentials.topic
        self.environment = credentials.environment
        self.transport = transport
        self.clock = clock
    }

    public func send(_ message: BookPushMessage) async -> APNsOutcome {
        // This key reaches one environment; a token from the other one is not ours to try.
        guard message.environment == environment else { return .discarded }
        guard (1 ... 256).contains(message.token.count), message.payload.count <= 4096,
              message.collapseID.utf8.count <= 64 else { return .discarded }
        let now = clock()
        guard message.expiration > now else { return .discarded }
        let host = environment == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        let device = message.token.map { String(format: "%02x", $0) }.joined()
        let id = UUID().uuidString.lowercased()
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(device)")!)
        request.httpMethod = "POST"
        request.httpBody = message.payload
        guard let authorization = try? signer.authorization(now: Int64(now.timeIntervalSince1970)) else {
            return .providerPaused
        }
        request.setValue("bearer " + authorization, forHTTPHeaderField: "authorization")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(String(Int64(message.expiration.timeIntervalSince1970)), forHTTPHeaderField: "apns-expiration")
        request.setValue(id, forHTTPHeaderField: "apns-id")
        request.setValue(message.collapseID, forHTTPHeaderField: "apns-collapse-id")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let response: APNsResponse
        do { response = try await transport.perform(request, timeout: 20) }
        catch { return .retry(delayMilliseconds: 900_000) }   // unknown delivery
        let fromApple = response.negotiatedHTTP2 || response.apnsID?.lowercased() == id
        guard fromApple else { return .retry(delayMilliseconds: 900_000) }
        return .classify(status: response.status, body: response.body)
    }
}

// MARK: - The push

public actor BookPush {
    public struct Retry: Sendable {
        public var maximumAttempts: Int
        public var maximumDelay: Double
        public init(maximumAttempts: Int = 3, maximumDelay: Double = 300) {
            self.maximumAttempts = max(1, maximumAttempts)
            self.maximumDelay = maximumDelay
        }
    }

    public static let notifyHeader = "x-baton-notify-device"
    /// How long Apple keeps trying an offline phone: the reaction design's hour.
    public static let expiry: TimeInterval = 3600
    /// How long a book whose chapter 1 is stored waits for its device's first token: the same
    /// hour. Later than that, the phone's activation or background refresh has said it.
    public static let pendingWindow: TimeInterval = expiry
    /// An armed watch whose book is not in the store yet is the submission in progress; older
    /// than this, the book is gone.
    static let submissionGrace: TimeInterval = 120

    public nonisolated let store: BookPushStore
    public nonisolated let isOn: Bool
    /// The one environment this gateway's key reaches; a token from the other is "unavailable".
    public nonisolated let environment: PushEnvironment
    private let sender: (any BookPushSending)?
    private let retry: Retry
    private let sleep: @Sendable (Double) async -> Void
    private let log: @Sendable (String) -> Void
    private let clock: @Sendable () -> Date
    private let jobExists: @Sendable (String) -> Bool
    private var paused = false

    public init(store: BookPushStore, sender: (any BookPushSending)?, environment: PushEnvironment = .production,
                retry: Retry = Retry(),
                sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                log: @escaping @Sendable (String) -> Void = { _ in },
                clock: @escaping @Sendable () -> Date = { Date() },
                jobExists: @escaping @Sendable (String) -> Bool = { _ in true }) {
        self.clock = clock
        self.jobExists = jobExists
        self.store = store
        self.sender = sender
        self.isOn = sender != nil
        self.environment = environment
        self.retry = retry
        self.sleep = sleep
        self.log = log
    }

    /// The renderer stored chapter `chapterIndex + 1` of `jobID`. Only chapter 1 counts, and
    /// its first event settles the watch: sent now when the device has a token (and used,
    /// whatever Apple answers), kept for `pendingWindow` when it has none yet, dropped when push
    /// is paused. A later event for the same book (Download Again, Render Again) finds no watch.
    public func chapterReady(jobID: String, chapterIndex: Int) async {
        guard chapterIndex == 0 else { return }
        tidy()
        guard let watch = store.watch(for: jobID), watch.readyAt == nil else { return }
        guard let sender, !paused else { store.removeWatch(jobID: jobID); return }
        if let device = store.device(watch.deviceID), device.environment == environment {
            store.removeWatch(jobID: jobID)
            await announce(jobID: jobID, to: device, with: sender)
        } else {
            store.markPending(jobID: jobID, at: clock())
            log("book push: book \(jobID.prefix(12)) waits up to an hour for device \(watch.deviceID.prefix(8))'s token")
        }
    }

    /// A device's token arrived: the books whose chapter 1 waited for it are told, once.
    public func deviceRegistered(_ deviceID: String) async {
        tidy()
        guard let sender, !paused, let device = store.device(deviceID), device.environment == environment else { return }
        for watch in store.takePending(deviceID: deviceID) {
            await announce(jobID: watch.jobID, to: device, with: sender)
        }
    }

    /// Pending announcements past their hour, and watches whose book is gone.
    private func tidy() {
        let now = clock()
        store.removeWatches { watch in
            if let ready = watch.readyAt { return now.timeIntervalSince(ready) > Self.pendingWindow || !jobExists(watch.jobID) }
            return now.timeIntervalSince(watch.createdAt) > Self.submissionGrace && !jobExists(watch.jobID)
        }
    }

    /// At most `retry.maximumAttempts` tries; the watch is already used.
    private func announce(jobID: String, to device: BookPushStore.Device, with sender: any BookPushSending) async {
        guard let token = Self.bytes(hex: device.token) else { return }
        let reference = Self.reference(deviceID: device.id, jobID: jobID)
        for attempt in 1 ... retry.maximumAttempts {
            let message = BookPushMessage(token: token, environment: device.environment,
                                          payload: Self.payload(reference: reference),
                                          collapseID: "book-" + reference,
                                          expiration: clock().addingTimeInterval(Self.expiry))
            switch await sender.send(message) {
            case .accepted:
                log("book push: book \(jobID.prefix(12)) announced to device \(device.id.prefix(8))")
                return
            case .invalidToken:
                log("book push: device \(device.id.prefix(8)) token refused by Apple, removed")
                store.remove(deviceID: device.id)
                return
            case let .inactive(timestamp):
                // An unregistration older than the registration is about an earlier token.
                if Double(timestamp) / 1000 >= device.registeredAt.timeIntervalSince1970 {
                    log("book push: device \(device.id.prefix(8)) no longer registered with Apple, removed")
                    store.remove(deviceID: device.id)
                }
                return
            case .providerPaused:
                paused = true
                log("book push: paused, Apple refused this gateway's key or request; fix the APNs settings and restart")
                return
            case .discarded:
                return
            case let .retry(delay):
                guard attempt < retry.maximumAttempts else {
                    log("book push: book \(jobID.prefix(12)) not announced after \(attempt) attempts; the phone's refresh will find it")
                    return
                }
                await sleep(min(Double(delay) / 1000, retry.maximumDelay))
            }
        }
    }

    // MARK: Routes

    public nonisolated func routes() -> [Router.Route] {
        [Router.Route(methods: ["PUT", "DELETE"], pattern: .prefix("/v1/push/devices/"),
                      handler: { request, deviceID in self.device(request, deviceID: deviceID) })]
    }

    nonisolated func device(_ request: HTTPRequestMessage, deviceID: String) -> Data {
        guard BookPushStore.isDeviceID(deviceID) else {
            return httpErrorResponse(status: "400 Bad Request", message: "bad device id")
        }
        if request.method.uppercased() == "DELETE" {
            store.remove(deviceID: deviceID)
            return httpResponse(status: "200 OK", body: #"{"ok":true}"#)
        }
        guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
              let token = json["token"] as? String, BookPushStore.isToken(token.lowercased()),
              let raw = json["environment"] as? String, let environment = PushEnvironment(rawValue: raw) else {
            return httpErrorResponse(status: "400 Bad Request", message: "expected a hex token and an environment")
        }
        // Push off, or a token this key cannot reach (a development build against a production
        // key): unavailable, and nothing kept. The phone asks again later and stays quiet.
        guard isOn, environment == self.environment else {
            return httpErrorResponse(status: "503 Service Unavailable",
                                     message: isOn ? "push is not available for this build" : "push is not set up on this Baton server")
        }
        do {
            try store.register(deviceID: deviceID, token: token, environment: environment)
        } catch {
            return httpErrorResponse(status: "500 Internal Server Error", message: "could not keep the device")
        }
        // A first book whose chapter 1 came before the token is told now, after the answer.
        Task { await self.deviceRegistered(deviceID) }
        return httpResponse(status: "200 OK", body: #"{"ok":true}"#)
    }

    // MARK: What reaches Apple

    /// Ties a push to a book for the phone, which knows its device id, and for nobody else.
    public static func reference(deviceID: String, jobID: String) -> String {
        let digest = SHA256.hash(data: Data(("baton-book-push v1|" + deviceID + "|" + jobID).utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    /// Fixed words, no book: the title is the phone's to say.
    public static func payload(reference: String) -> Data {
        let object: [String: Any] = [
            "aps": [
                "alert": ["title": "Chapter 1 is ready", "body": "Your book has started. Open Baton to listen."],
                "sound": "default",
                "content-available": 1,
            ],
            "baton": ["v": 1, "route": "books", "ref": reference],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func bytes(hex: String) -> Data? {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data.isEmpty ? nil : data
    }
}
