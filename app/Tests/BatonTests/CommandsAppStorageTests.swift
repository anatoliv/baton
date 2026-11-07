import Foundation
import Testing

/// A `Commands` type does not receive a scene's `.defaultAppStorage`, so a
/// store-less `@AppStorage` in one writes `UserDefaults.standard`. That is the owner's real
/// `io.tonebox.baton` domain even in a `-baton.defaultsSuite` probe: Help > What's New in a
/// probe on 2026-10-23 rewrote the owner's plist and did not switch the probe's Help window.
///
/// A `Commands` body cannot be instantiated in a test, so this reads the source: every
/// `@AppStorage` inside a `struct …: Commands` in the Mac app must name its store.
@Suite("Menu commands name their defaults store")
struct CommandsAppStorageTests {
    private var sourcesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Baton")
    }

    /// Each `struct X: Commands {` body, up to the first closing brace at column 0.
    private func commandsBodies() throws -> [(name: String, body: String)] {
        let header = try Regex(#"(?m)^struct (\w+): Commands \{$"#)
        var found: [(String, String)] = []
        let files = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in text.matches(of: header) {
                let rest = text[match.range.upperBound...]
                let end = rest.range(of: "\n}\n")?.lowerBound ?? rest.endIndex
                found.append((String(text[match.range].dropFirst("struct ".count)
                    .prefix { $0 != ":" }), String(rest[..<end])))
            }
        }
        return found
    }

    /// The `@AppStorage(…)` argument lists in `body`, parentheses balanced across lines.
    private func appStorageArguments(in body: String) -> [String] {
        var result: [String] = []
        var searchStart = body.startIndex
        while let open = body.range(of: "@AppStorage(", range: searchStart..<body.endIndex) {
            var depth = 1
            var index = open.upperBound
            while index < body.endIndex, depth > 0 {
                if body[index] == "(" { depth += 1 } else if body[index] == ")" { depth -= 1 }
                index = body.index(after: index)
            }
            result.append(String(body[open.upperBound..<index]))
            searchStart = index
        }
        return result
    }

    @Test("Every @AppStorage in a Commands type passes store:")
    func commandsAppStorageNamesStore() throws {
        let bodies = try commandsBodies()
        // The sweep found the menu types it is meant to guard, so an empty walk can't pass.
        #expect(bodies.contains { $0.name == "HelpMenuCommands" })
        #expect(bodies.contains { $0.name == "GoMenuCommands" })
        for (name, body) in bodies {
            for argument in appStorageArguments(in: body) {
                #expect(argument.contains("store: BatonStorage.defaults"),
                        "\(name): @AppStorage(\(argument) names no store, so it writes .standard")
            }
        }
    }
}
