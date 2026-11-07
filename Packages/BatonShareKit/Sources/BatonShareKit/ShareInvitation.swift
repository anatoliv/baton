import Foundation

/// An incoming link, including a recognizable share whose key was omitted or damaged.
/// Keys remain in memory and are never part of a service URL or diagnostic description.
public struct ShareInvitation: Hashable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    /// `book` is a whole-book link (`/b/`, specs/book-sharing.md Phase 2). The apps make and list
    /// them but never receive one natively: a `/b/` link opens in the browser player.
    public enum Kind: String, Codable, Sendable { case song, mixtape, book }
    public let kind: Kind
    public let id: String
    public let key: Data?
    /// The server that made the link (`https://host[:port]`), which is where it is received
    /// from. Nil for a `baton://` link, which names no server.
    public let origin: URL?

    public init(id: String, key: Data?, kind: Kind = .song, origin: URL? = nil) {
        self.kind = kind
        self.id = id
        self.key = key.flatMap { $0.count == ShareCrypto.keyLength ? $0 : nil }
        self.origin = origin
    }

    /// A link Baton opens itself (O4 in specs/self-hosted-services-gating.md): one on a listed
    /// host (`ShareLink.hosts`), or on `shareServer`, the user's own share server, exactly (same
    /// scheme, host and port). A link from any other server is nil here and belongs to the
    /// browser, where that server's own player plays it.
    public init?(url: URL, shareServer: URL? = nil) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil else { return nil }
        let shareID: String
        let kind: Kind
        var origin: URL?
        let ownServer = shareServer.flatMap { ShareServer.address($0.absoluteString) }
        if parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
           let pathKind = Self.pathKinds[String(parts.percentEncodedPath.prefix(3))],
           let linkOrigin = ShareServer.origin(of: url),
           (ShareLink.hosts.contains(host) && (parts.port == nil || parts.port == 443)) || linkOrigin == ownServer {
            kind = pathKind
            shareID = String(parts.percentEncodedPath.dropFirst(3))
            origin = linkOrigin
        } else if parts.scheme == "baton", ["share", "mixtape"].contains(parts.host ?? ""), parts.port == nil {
            kind = parts.host == "mixtape" ? .mixtape : .song
            shareID = String(parts.percentEncodedPath.dropFirst())
        } else { return nil }
        guard ShareLink.isValidID(shareID) else { return nil }
        let fragment = parts.percentEncodedFragment
        let key = fragment.flatMap(Base64URL.decode).flatMap { bytes in
            bytes.count == ShareCrypto.keyLength && Base64URL.encode(bytes) == fragment ? bytes : nil
        }
        self.init(id: shareID, key: key, kind: kind, origin: origin)
    }

    private static let pathKinds: [String: Kind] = ["/s/": .song, "/m/": .mixtape, "/b/": .book]

    /// The link's path: `/s/<id>`, `/m/<id>` or `/b/<id>`.
    public var path: String {
        switch kind {
        case .song: "/s/\(id)"
        case .mixtape: "/m/\(id)"
        case .book: "/b/\(id)"
        }
    }

    public func url(base: URL) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.path = path
        parts.query = nil; parts.fragment = key.map(Base64URL.encode)
        return parts.url!
    }

    /// The link on its own server's web player, or on `fallback` for a `baton://` link. Nil when
    /// neither names a server.
    public func browserURL(fallback: URL? = nil) -> URL? {
        guard let base = origin ?? fallback,
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.path = path
        // AASA excludes this query, so choosing the browser does not reopen Baton. `/b/` is not
        // in the association at all, so a book link needs no query to reach the browser.
        if kind != .book { parts.queryItems = [URLQueryItem(name: "web", value: "1")] }
        parts.fragment = key.map(Base64URL.encode)
        return parts.url
    }

    public var description: String { "ShareInvitation(\(kind.rawValue), \(id), key withheld)" }
    public var debugDescription: String { description }
}

/// Counts listened time rather than seeking distance. All beacons are once per sheet session.
public struct SharedSongListening: Sendable {
    public private(set) var seconds: Double = 0
    private var lastPosition: Double?
    private var sentStart = false
    private var sent30 = false
    private var sentEnd = false

    public init() {}

    public mutating func resetPosition() { lastPosition = nil }

    public mutating func observe(position: Double, wallSeconds: Double, playing: Bool) -> [PlayerEvent.Kind] {
        guard position.isFinite, wallSeconds.isFinite else { return [] }
        defer { lastPosition = position }
        guard playing, let previous = lastPosition else { return [] }
        let delta = position - previous
        // A seek or an unmeasured/stalled timer interval is not evidence of listening.
        guard delta > 0, wallSeconds > 0, wallSeconds <= 2, delta <= wallSeconds + 0.25 else { return [] }
        seconds += min(delta, wallSeconds)
        var events: [PlayerEvent.Kind] = []
        if !sentStart { sentStart = true; events.append(.playStarted) }
        if seconds >= 30, !sent30 { sent30 = true; events.append(.played30s) }
        return events
    }

    public mutating func finished(successfully: Bool) -> [PlayerEvent.Kind] {
        guard successfully, !sentEnd else { return [] }
        sentEnd = true
        return [.playCompleted]
    }
}
