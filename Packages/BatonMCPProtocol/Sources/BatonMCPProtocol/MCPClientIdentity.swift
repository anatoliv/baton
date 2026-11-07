import Foundation

/// Names the MCP client behind a request, for the log.
///
/// The Mac 0.20.16 crash started in a `speak_summary` call and the log could not say which
/// agent made it. A client that opens a session declares itself in `initialize`'s `clientInfo`;
/// a stateless one, such as the bundled `baton-say`, only has its User-Agent header. Both are
/// the caller's own text, so control and line-break characters are dropped (a newline would let it forge a log
/// line) and the result is capped.
public enum MCPClientIdentity {
    public static let maxLength = 80

    /// `clientInfo`'s "name version", else the User-Agent, else "unknown client".
    public static func describe(clientInfo: Any?, userAgent: String?) -> String {
        let info = clientInfo as? [String: Any]
        let name = clean(info?["name"] as? String)
        if !name.isEmpty {
            let version = clean(info?["version"] as? String)
            return capped(version.isEmpty ? name : "\(name) \(version)")
        }
        let agent = clean(userAgent)
        return agent.isEmpty ? "unknown client" : capped(agent)
    }

    private static func clean(_ text: String?) -> String {
        guard let text else { return "" }
        // `.newlines` as well: U+2028 and U+2029 break a line but are not control characters.
        let dropped = CharacterSet.controlCharacters.union(.newlines)
        let kept = text.unicodeScalars.filter { !dropped.contains($0) }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
    }

    private static func capped(_ text: String) -> String { String(text.prefix(maxLength)) }
}
