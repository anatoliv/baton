import BatonShareKit
import CoreFoundation
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The APNs pieces two senders share: the share service's dormant reaction push
// (`BatonShareServer/ShareReactionPush*.swift`) and the gateway's book-ready push
// (`BatonGatewayCore/BookPush.swift`, specs/book-ready-push.md). Moved here from the share
// service unchanged in behaviour, so both read Apple's answers and sign their requests the same
// way rather than in two copies that drift apart.

public enum PushEnvironment: String, Sendable, Codable { case sandbox, production }

public enum APNsProviderFailure: Error { case invalid, transport, deadline }

public struct APNsResponse: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "APNsResponse(redacted)" }
    public var debugDescription: String { description }
    public let status: Int
    public let body: Data
    public let negotiatedHTTP2: Bool
    /// The `apns-id` header Apple answered with, which echoes the one the request set. Nil when
    /// the answer carried none.
    public let apnsID: String?

    public init(status: Int, body: Data, negotiatedHTTP2: Bool, apnsID: String? = nil) {
        self.status = status; self.body = body; self.negotiatedHTTP2 = negotiatedHTTP2; self.apnsID = apnsID
    }
}

/// Never stringify a request: its path and authorization contain protected material.
public protocol APNsTransport: Sendable {
    /// Must cap response at 4096 bytes and settle/cancel all I/O before returning.
    func perform(_ request: URLRequest, timeout: TimeInterval) async throws -> APNsResponse
}

/// What one APNs answer means for the sender.
public enum APNsOutcome: Equatable, Sendable {
    case accepted // APNs accepted; does not mean delivered/displayed/read.
    case inactive(timestampMilliseconds: Int64)
    case invalidToken
    case retry(delayMilliseconds: Int64)
    case providerPaused
    case discarded

    /// Response bytes never become logs/errors; unknown or oversized bodies fail conservatively.
    public static func classify(status: Int, body: Data) -> Self {
        guard body.count <= 4096 else { return .providerPaused }
        if status == 200 { return .accepted }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let reason = json?["reason"] as? String
        if status == 410 {
            guard ["Unregistered", "ExpiredToken"].contains(reason ?? ""),
                  let number = json?["timestamp"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  number.doubleValue < Double(Int64.max),
                  number.doubleValue.rounded() == number.doubleValue
            else { return .discarded }
            return .inactive(timestampMilliseconds: number.int64Value)
        }
        if status == 400, reason == "BadDeviceToken" { return .invalidToken }
        if status == 429, reason == "TooManyRequests" { return .retry(delayMilliseconds: 60_000) }
        if (500 ... 599).contains(status) { return .retry(delayMilliseconds: 900_000) }
        // Credential/topic/payload/provider-token-rate errors require an explicit fix/resume.
        if [400, 403, 404, 405, 413, 429].contains(status) { return .providerPaused }
        return .discarded
    }
}

/// The provider token APNs takes as `authorization: bearer …`: an ES256 JWT over the team and
/// the issue time, signed with the auth key. Reused for 50 minutes (Apple refuses one older than
/// an hour and throttles one renewed more often than every 20); a clock that went backwards
/// never yields a future-issued token.
public struct APNsTokenSigner {
    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private var token: (issuedAt: Int64, value: String)?

    public init(key: P256.Signing.PrivateKey, keyID: String, teamID: String) throws {
        guard Self.isAppleID(keyID), Self.isAppleID(teamID) else { throw APNsProviderFailure.invalid }
        self.key = key; self.keyID = keyID; self.teamID = teamID
    }

    /// A key or team ID as Apple writes them: ten capital letters and digits.
    public static func isAppleID(_ value: String) -> Bool {
        value.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil
    }

    /// `now` in seconds since 1970.
    public mutating func authorization(now: Int64) throws -> String {
        if let token, now >= token.issuedAt, now - token.issuedAt < 3000 { return token.value }
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID], options: .sortedKeys)
        let claims = try JSONSerialization.data(withJSONObject: ["iss": teamID, "iat": now], options: .sortedKeys)
        let input = Base64URL.encode(header) + "." + Base64URL.encode(claims)
        let signature = try key.signature(for: Data(input.utf8)).rawRepresentation
        let value = input + "." + Base64URL.encode(signature)
        token = (now, value); return value
    }
}

/// Ephemeral TLS-default URLSession, no cookies/cache, redirects denied, bounded streaming
/// body and per-attempt resource deadline. Completion arrives only after I/O has settled.
/// FoundationNetworking may not supply h2 metrics: absence fails closed, never counts success.
/// On Linux it never does (D-17), so every answer there is a retry for a sender that requires
/// h2 (the reaction push). The book push also accepts Apple's echo of its own `apns-id`
/// (specs/book-ready-push.md, decision 4); an AsyncHTTPClient transport is the follow-up if that
/// does not hold on the Linux home server.
public struct URLSessionAPNsTransport: APNsTransport {
    // Only synthetic test protocols inject here; production always uses the default TLS stack.
    let protocolClass: URLProtocol.Type?
    public init(protocolClass: URLProtocol.Type? = nil) { self.protocolClass = protocolClass }
    public func perform(_ request: URLRequest, timeout: TimeInterval) async throws -> APNsResponse {
        guard (0 ... 20).contains(timeout), timeout > 0, request.url?.scheme == "https",
              ["api.push.apple.com", "api.sandbox.push.apple.com"].contains(request.url?.host ?? ""),
              request.url?.port == nil, request.url?.user == nil, request.url?.password == nil,
              request.url?.query == nil, request.url?.fragment == nil,
              request.httpMethod == "POST", (request.httpBody?.count ?? 4097) <= 4096 else {
            throw APNsProviderFailure.invalid
        }
        let attempt = APNsSessionAttempt(timeout: timeout, protocolClass: protocolClass)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { attempt.start(request, continuation: $0) }
        }, onCancel: { attempt.cancel() })
    }
}

private final class APNsSessionAttempt: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let timeout: TimeInterval
    private let protocolClass: URLProtocol.Type?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<APNsResponse, any Error>?
    private var cancelled = false
    // Delegate callbacks are serialized by the session's single operation queue.
    private var bytes = Data()
    private var status: Int?
    private var apnsID: String?
    private var http2 = false
    // Set when the answer is refused for size. The cancel that follows is a request, not a
    // result: corelibs URLSession on Linux can still complete the task without an error, so
    // the refusal itself settles the attempt as a failure.
    private var refused = false
    init(timeout: TimeInterval, protocolClass: URLProtocol.Type?) {
        self.timeout = timeout; self.protocolClass = protocolClass
    }
    func start(_ request: URLRequest, continuation: CheckedContinuation<APNsResponse, any Error>) {
        lock.lock(); defer { lock.unlock() }
        if cancelled { continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let config = URLSessionConfiguration.ephemeral
        if let protocolClass { config.protocolClasses = [protocolClass] }
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false; config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        self.session = session
        let task = session.dataTask(with: request); self.task = task; task.resume()
    }
    func cancel() { lock.lock(); cancelled = true; task?.cancel(); lock.unlock() }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, completionHandler: completionHandler)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        answer(challenge, completionHandler: completionHandler)
    }
    private func answer(_ challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Provider authority comes only from its injected bearer. TLS still uses system trust.
        if challenge.protectionSpace.authenticationMethod == "NSURLAuthenticationMethodServerTrust" {
            completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.cancelAuthenticationChallenge, nil) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse,
              response.expectedContentLength <= 4096 else { refused = true; completionHandler(.cancel); return }
        status = response.statusCode
        apnsID = response.value(forHTTPHeaderField: "apns-id")
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !refused, data.count <= 4096 - bytes.count else { refused = true; dataTask.cancel(); return }
        bytes.append(data)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        http2 = metrics.transactionMetrics.count == 1 && metrics.transactionMetrics.first?.networkProtocolName == "h2"
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let continuation = self.continuation; self.continuation = nil
        self.task = nil; self.session = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if error != nil || status == nil || refused { continuation?.resume(throwing: APNsProviderFailure.transport) }
        else {
            continuation?.resume(returning: APNsResponse(status: status!, body: bytes, negotiatedHTTP2: http2,
                                                         apnsID: apnsID))
        }
    }
}
