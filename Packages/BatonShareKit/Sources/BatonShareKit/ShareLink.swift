import Foundation

/// A share link: `https://<share server>/s/<id>#<key>` (spec §1).
///
/// The key is the whole fragment, so a link either carries a usable key or it does not; there is
/// no second field to get wrong. Built and parsed only here, so the app's share sheet, the deep
/// link route and the tests all agree on what a link is.
public struct ShareLink: Equatable, Sendable {
    /// Hosts whose `/s/` links open in Baton without any setting: the developer's own share
    /// server and its www alias, which the apps' associated domains also list (O4 in
    /// specs/self-hosted-services-gating.md). They are link hosts only, never a default for
    /// uploading: sharing goes to the server the user sets (`ShareServer`), and a link a user's
    /// own server made opens in the app through `ShareInvitation(url:shareServer:)`.
    public static let hosts: Set<String> = ["batonmusic.app", "www.batonmusic.app"]

    public let id: String
    public let key: Data

    public init(id: String, key: Data) {
        self.id = id
        self.key = key
    }

    /// The link to hand to a friend.
    public func url(base: URL) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.path = "/s/\(id)"
        components.fragment = Base64URL.encode(key)
        return components.url!
    }

    /// Parses a link. `nil` for anything that is not a share link with a complete key.
    ///
    /// - Parameter allowedHosts: pass `nil` to accept any host (a local test server).
    public init?(url: URL, allowedHosts: Set<String>? = ShareLink.hosts) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), components.user == nil,
              components.password == nil, components.query == nil,
              components.percentEncodedPath.hasPrefix("/s/")
        else { return nil }
        if let allowedHosts {
            guard allowedHosts.contains(host), components.scheme?.lowercased() == "https",
                  components.port == nil || components.port == 443 else { return nil }
        }
        let id = String(components.percentEncodedPath.dropFirst(3))
        guard Self.isValidID(id), let fragment = components.percentEncodedFragment,
              let key = Base64URL.decode(fragment), key.count == ShareCrypto.keyLength,
              Base64URL.encode(key) == fragment else { return nil }
        self.init(id: id, key: key)
    }

    /// A share id is 16 bytes of base64url: exactly 22 characters from that alphabet, in the
    /// one spelling that round-trips. The last character carries four unused bits, so without the
    /// round-trip check several strings would name the same id.
    public static func isValidID(_ id: String) -> Bool {
        guard id.count == 22, let bytes = Base64URL.decode(id), bytes.count == 16 else { return false }
        return Base64URL.encode(bytes) == id
    }
}

/// The share server a user names in Settings, Sharing (specs/self-hosted-services-gating.md,
/// section 4). There is no default: a fresh install has none, and sharing refuses before any
/// request until one is set. The install secret travels only to this address, so it must be
/// HTTPS; a loopback `http` base is a DEBUG probe's, chosen by the app, never typed here.
public enum ShareServer {
    /// The origin a typed address names (`https://host[:port]`, lowercased, no default port),
    /// or nil for anything else: another scheme, a user or password, a path, a query, a fragment.
    public static func address(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
              isOrigin(url) else { return nil }
        return origin(of: url)
    }

    /// Whether a client may talk to `base`: an HTTPS origin, or a plain-HTTP loopback probe
    /// service. Every client checks this before its first request.
    public static func isUsableBase(_ base: URL) -> Bool {
        guard isOrigin(base), let host = base.host?.lowercased() else { return false }
        switch base.scheme?.lowercased() {
        case "https": return true
        case "http": return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host)
        default: return false
        }
    }

    /// `scheme://host[:port]` of a link, the server that made it, for managing it later and for
    /// receiving it. Nil for a link with no host (`baton://share/...`).
    public static func origin(of url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        let defaultPort = scheme == "https" ? 443 : 80
        if let port = url.port, port != defaultPort { parts.port = port }
        return parts.url
    }

    private static func isOrigin(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return false }
        return parts.path.isEmpty || parts.path == "/"
    }
}
