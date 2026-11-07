import XCTest
@testable import BatonMCPProtocol

/// Which MCP client asked Baton to speak. The 0.20.16 crash came from a
/// `speak_summary` call and nothing in the log said whose, so the server now names the caller.
/// These pin what it names and that a caller's own text cannot break the log line.
final class MCPClientIdentityTests: XCTestCase {
    func testClientInfoFromInitializeIsNamedWithItsVersion() {
        XCTAssertEqual(MCPClientIdentity.describe(
            clientInfo: ["name": "claude-code", "version": "2.1.4"], userAgent: "node"),
            "claude-code 2.1.4")
    }

    func testANameWithoutAVersionIsJustTheName() {
        XCTAssertEqual(MCPClientIdentity.describe(clientInfo: ["name": "codex"], userAgent: nil), "codex")
    }

    /// A stateless caller, `baton-say` among them, never sends `initialize`.
    func testWithoutClientInfoTheUserAgentNamesTheCaller() {
        XCTAssertEqual(MCPClientIdentity.describe(clientInfo: nil, userAgent: "curl/8.7.1"), "curl/8.7.1")
        XCTAssertEqual(MCPClientIdentity.describe(clientInfo: ["name": "  "], userAgent: "curl/8.7.1"),
                       "curl/8.7.1", "a blank name is no name")
    }

    func testWithNeitherTheCallerIsUnknown() {
        XCTAssertEqual(MCPClientIdentity.describe(clientInfo: nil, userAgent: nil), "unknown client")
        XCTAssertEqual(MCPClientIdentity.describe(clientInfo: "not an object", userAgent: ""), "unknown client")
    }

    func testControlCharactersAreDroppedAndTheLengthIsCapped() {
        let forged = MCPClientIdentity.describe(clientInfo: ["name": "evil\nspeak_summary called by me"],
                                                userAgent: nil)
        XCTAssertFalse(forged.contains("\n"), "a newline would let a caller forge a second log line")
        for separator in ["\u{2028}", "\u{2029}"] {
            let split = MCPClientIdentity.describe(clientInfo: ["name": "a\(separator)b"], userAgent: nil)
            XCTAssertEqual(split, "ab", "a Unicode line or paragraph separator breaks the log line too")
        }
        let long = MCPClientIdentity.describe(clientInfo: ["name": String(repeating: "x", count: 500)],
                                              userAgent: nil)
        XCTAssertEqual(long.count, MCPClientIdentity.maxLength)
    }
}
