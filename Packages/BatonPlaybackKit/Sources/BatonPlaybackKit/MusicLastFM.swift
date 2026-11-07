
import CryptoKit
import Foundation
import Observation
import OSLog
import BatonSubsonicKit
import BatonSubsonicModels

private let lastfmLog = Logger(subsystem: "io.tonebox.baton", category: "LastFM")

/// Scrobbles to **Last.fm**. Unlike ListenBrainz (a single token), Last.fm needs an app
/// **API key + shared secret** (register a free API account at last.fm/api/account/create)
/// plus a one-time **browser authorization** that yields a session key. All three persist.
/// Requests are signed with the Last.fm md5 `api_sig` scheme.
///
/// This owns only the Last.fm credentials + wire format; scheduling (threshold, dedup, podcast
/// exclusion, offline retry, batching) is `ScrobbleService`'s job.
@MainActor
@Observable
public final class MusicLastFM: ScrobbleDestination {
    public var apiKey: String { didSet { BatonStorage.defaults.set(apiKey, forKey: Self.keyKey) } } // public identifier
    public var apiSecret: String { didSet { NavidromeKeychain.setSecret(apiSecret, account: Self.secretKey) } } // Keychain
    public private(set) var sessionKey: String { didSet { NavidromeKeychain.setSecret(sessionKey, account: Self.sessionKeyKey) } } // Keychain
    /// The token from a `getToken` request, awaiting the user's browser authorization.
    public private(set) var pendingToken: String?

    @ObservationIgnored public static let keyKey = "tonebox.music.lastfm.apiKey"
    @ObservationIgnored public static let secretKey = "tonebox.music.lastfm.apiSecret"
    @ObservationIgnored public static let sessionKeyKey = "tonebox.music.lastfm.sessionKey"
    @ObservationIgnored private let endpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    @ObservationIgnored private let session: URLSession

    public var isConnected: Bool { !sessionKey.isEmpty }
    public var hasCredentials: Bool {
        !apiKey.trimmingCharacters(in: .whitespaces).isEmpty && !apiSecret.trimmingCharacters(in: .whitespaces).isEmpty
    }

    public init(session: URLSession = .shared) {
        self.session = session
        let d = BatonStorage.defaults
        apiKey = d.string(forKey: Self.keyKey) ?? ""
        // Secret + session key from the Keychain (migrate-on-read handles existing installs).
        apiSecret = NavidromeKeychain.secret(account: Self.secretKey) ?? ""
        sessionKey = NavidromeKeychain.secret(account: Self.sessionKeyKey) ?? ""
    }

    /// Re-read the key, secret and session, for when storage changed underneath this object.
    ///
    /// Same reason as `MusicScrobbler.reload` and for the same event: a settings import
    /// writes all three and this object read them at launch. It matters
    /// most for `sessionKey`, because `isConnected` is derived from it — a stale empty one
    /// makes `checkSession()` answer `.missing` without a request, so the import would report
    /// "not connected" over a session it had just been handed.
    public func reload() {
        apiKey = BatonStorage.defaults.string(forKey: Self.keyKey) ?? ""
        apiSecret = NavidromeKeychain.secret(account: Self.secretKey) ?? ""
        sessionKey = NavidromeKeychain.secret(account: Self.sessionKeyKey) ?? ""
    }

    // MARK: - Auth (two-step browser flow)

    /// Why the last Authorize or Finish did not get anywhere, in words for the Settings pane.
    /// Nil when it worked or nothing was tried. Each of those steps used to `return` silently on
    /// any failure, so a refused key, no network and a missing browser hook all looked the same:
    /// nothing happened.
    public private(set) var authProblem: String?

    /// Step 1: get a request token and open the Last.fm authorization page in the browser.
    public func beginAuth() async {
        authProblem = nil
        guard hasCredentials else {
            authProblem = "Enter your Last.fm API key and shared secret first."
            return
        }
        guard let open = Self.openExternalURL else {
            lastfmLog.fault("Last.fm authorization has no browser opener installed")
            authProblem = "Baton could not open your browser for Last.fm."
            return
        }
        let json: [String: Any]
        do {
            json = try await authCall(["method": "auth.getToken"])
        } catch {
            authProblem = Self.describe(error)
            return
        }
        guard let token = json["token"] as? String,
              let url = URL(string: "https://www.last.fm/api/auth/?api_key=\(apiKey)&token=\(token)") else {
            authProblem = "Last.fm did not send a sign-in token. Try again."
            return
        }
        pendingToken = token
        open(url)
    }

    /// Opens the Last.fm authorization page. Installed by the host app at launch (NSWorkspace in
    /// `BatonApp.init` on macOS, UIApplication in `MobileModel` on iOS) so this file stays
    /// platform-neutral. Nil until then, and `beginAuth` says so rather than dropping the page:
    /// a no-op default is how the Mac shipped a button that did nothing.
    public nonisolated(unsafe) static var openExternalURL: (@Sendable (URL) -> Void)?

    /// Step 2 (after the user authorizes in the browser): exchange the token for a session.
    /// The token stays pending on failure, so approving it and pressing Finish again works.
    public func completeAuth() async {
        authProblem = nil
        guard let token = pendingToken else {
            authProblem = "Click Authorize in browser first."
            return
        }
        let json: [String: Any]
        do {
            json = try await authCall(["method": "auth.getSession", "token": token])
        } catch {
            authProblem = Self.describe(error)
            return
        }
        guard let sessionDict = json["session"] as? [String: Any],
              let key = sessionDict["key"] as? String else {
            authProblem = "Last.fm did not send a session. Try Authorize again."
            return
        }
        sessionKey = key
        pendingToken = nil
    }

    /// A Last.fm failure in a sentence. Last.fm's own message says which key or token it refused.
    private static func describe(_ error: Error) -> String {
        switch error {
        case ScrobbleError.service(let message): return message
        case ScrobbleError.http(let status): return "Last.fm answered with HTTP \(status). Try again later."
        default: return "Could not reach Last.fm: \(error.localizedDescription)"
        }
    }

    public func disconnect() { sessionKey = ""; pendingToken = nil; authProblem = nil }

    // MARK: - ScrobbleDestination

    public var destinationID: String { "lastfm" }
    public var isActive: Bool { isConnected }
    /// Last.fm's `track.scrobble` accepts up to 50 scrobbles per request via array notation.
    public var maxBatch: Int { 50 }

    public func sendNowPlaying(_ scrobble: Scrobble) async {
        guard isConnected else { return }
        var params: [String: String] = ["method": "track.updateNowPlaying", "sk": sessionKey]
        params["artist"] = scrobble.artist
        params["track"] = scrobble.track
        if let album = scrobble.album { params["album"] = album }
        if let seconds = scrobble.durationSeconds { params["duration"] = String(seconds) }
        _ = try? await call(params, post: true)
    }

    public func submit(_ batch: [Scrobble]) async throws {
        guard isConnected, !batch.isEmpty else { return }
        var params: [String: String] = ["method": "track.scrobble", "sk": sessionKey]
        // Array notation: artist[i]/track[i]/timestamp[i]/… — the timestamp is each track's start.
        for (i, scrobble) in batch.enumerated() {
            params["artist[\(i)]"] = scrobble.artist
            params["track[\(i)]"] = scrobble.track
            params["timestamp[\(i)]"] = String(scrobble.startedAt)
            if let album = scrobble.album { params["album[\(i)]"] = album }
            if let seconds = scrobble.durationSeconds { params["duration[\(i)]"] = String(seconds) }
        }
        _ = try await call(params, post: true)
    }

    // MARK: - Is this session still good?

    /// What Last.fm says about the session key Baton is holding.
    public enum SessionCheck: Equatable, Sendable {
        case missing
        case valid(user: String)
        /// It answered and would not accept the session — revoked, or the app's key changed.
        case rejected
        case failed(String)
    }

    /// Ask Last.fm whether the stored session still works.
    ///
    /// `isConnected` is a better claim than ListenBrainz's was — a session key only exists
    /// because someone completed the browser authorization — but it is still a fact about the
    /// past. A session revoked from a Last.fm settings page leaves this app showing "Last.fm
    /// connected" forever while every scrobble is refused, which is precisely the failure a
    /// connection badge exists to catch.
    ///
    /// `user.getInfo` with the session key is read-only: no listen is submitted.
    public func checkSession() async -> SessionCheck {
        guard isConnected, !apiKey.isEmpty else { return .missing }
        do {
            let json = try await call(["method": "user.getInfo", "sk": sessionKey])
            let user = (json["user"] as? [String: Any])?["name"] as? String ?? ""
            return .valid(user: user)
        } catch let ScrobbleError.service(message) {
            return Self.isCredentialRejection(message) ? .rejected : .failed(message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Whether a `ScrobbleError.service` message is Last.fm saying the credentials are the
    /// problem: 9 is "Invalid session key, please re-authenticate", 4 is authentication
    /// failed, 26 is a suspended API key. All three mean re-connecting, not waiting.
    ///
    /// One copy, because the connection badge and the retry queue have to agree. They did
    /// not: `checkSession` knew these three meant "re-authenticate" while
    /// `ScrobbleService.isTransient` filed every Last.fm error as retryable, so a revoked
    /// session filled the queue to its cap and started dropping the oldest listens.
    public static func isCredentialRejection(_ message: String) -> Bool {
        ["Last.fm 4:", "Last.fm 9:", "Last.fm 26:"].contains { message.hasPrefix($0) }
    }

    // MARK: - Request + signing

    /// The Last.fm `api_sig`: md5 of the params (sorted by name, concatenated as name+value)
    /// with the shared secret appended. Pure for testing.
    public static func signature(_ params: [String: String], secret: String) -> String {
        let concat = params.sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined() + secret
        let digest = Insecure.MD5.hash(data: Data(concat.utf8))
        return digest.map { String(format: "%02hhx", $0) }.joined()
    }

    /// Sign, send, and validate a Last.fm call. Throws on transport failure, a non-2xx status,
    /// or a Last.fm application error code so completed-listen submissions can be retried.
    @discardableResult
    private func call(_ extra: [String: String], post: Bool = false) async throws -> [String: Any] {
        let (status, data) = try await send(extra, post: post)
        if let failure = Self.failure(status: status, body: data) {
            lastfmLog.error("Last.fm HTTP \(status, privacy: .public): \(String(describing: failure), privacy: .public)")
            throw failure
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// `call` for the two sign-in steps, which need Last.fm's own sentence even from a 4xx.
    /// `failure` files a refused key or an unapproved token as a bare HTTP status, which is right
    /// for the retry queue and useless to someone looking at Settings.
    private func authCall(_ extra: [String: String]) async throws -> [String: Any] {
        let (status, data) = try await send(extra, post: false)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let code = json["error"] as? Int {
            lastfmLog.error("Last.fm sign-in HTTP \(status, privacy: .public): error \(code, privacy: .public)")
            throw ScrobbleError.service("Last.fm \(code): \(json["message"] as? String ?? "error \(code)")")
        }
        guard (200 ..< 300).contains(status) else { throw ScrobbleError.http(status) }
        return json
    }

    /// Sign and send one Last.fm call; the status and body, unjudged.
    private func send(_ extra: [String: String], post: Bool) async throws -> (status: Int, body: Data) {
        var params = extra
        params["api_key"] = apiKey
        params["api_sig"] = Self.signature(params, secret: apiSecret)
        params["format"] = "json" // format is excluded from the signature

        var request = URLRequest(url: endpoint)
        let body = params.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0.value)" }
            .joined(separator: "&")
        if post {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.data(using: .utf8)
        } else {
            request.url = URL(string: endpoint.absoluteString + "?" + body)
        }

        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 200, data)
    }

    /// The error a Last.fm answer carries, or nil when it succeeded. Pure, for testing.
    ///
    /// Last.fm can name a temporary condition in the body of a 4xx, which the status alone
    /// would file as a refusal, so those codes are reported as the service error they are.
    nonisolated static func failure(status: Int, body: Data) -> ScrobbleError? {
        let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        let code = json["error"] as? Int
        let service = code.map { ScrobbleError.service("Last.fm \($0): \(json["message"] as? String ?? "error \($0)")") }
        if !(200 ..< 300).contains(status) {
            if let code, temporaryErrorCodes.contains(code), let service { return service }
            return .http(status)
        }
        return service
    }

    /// 8 operation failed (try again), 11 service offline, 16 temporarily unavailable, 29 rate
    /// limit exceeded.
    nonisolated static let temporaryErrorCodes: Set<Int> = [8, 11, 16, 29]
}
