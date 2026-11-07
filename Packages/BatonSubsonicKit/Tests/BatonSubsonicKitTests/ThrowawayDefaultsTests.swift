import Foundation
import XCTest
@testable import BatonSubsonicKit

/// Test suites must not outlive the test process.
final class ThrowawayDefaultsTests: XCTestCase {
    private let uuid = "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0"

    func testOnlyNamespacedUUIDSuitesCountAsThrowaway() {
        let ns = ThrowawayDefaults.namespace
        XCTAssertTrue(ThrowawayDefaults.isThrowawayPlist("\(ns)music.\(uuid).plist"))
        XCTAssertTrue(ThrowawayDefaults.isThrowawayPlist("\(ns)friendsync.phone.\(uuid).plist"))

        // A fixed-name suite, another project's suite, the old un-namespaced form, and a
        // name that merely ends in something UUID-shaped are all left alone.
        XCTAssertFalse(ThrowawayDefaults.isThrowawayPlist("\(ns)music.plist"))
        XCTAssertFalse(ThrowawayDefaults.isThrowawayPlist("io.tonebox.tests.cycle-tonebox.tasks.labelFilter.plist"))
        XCTAssertFalse(ThrowawayDefaults.isThrowawayPlist("io.tonebox.tests.music.\(uuid).plist"))
        XCTAssertFalse(ThrowawayDefaults.isThrowawayPlist("\(ns)music\(uuid).plist"))
        XCTAssertFalse(ThrowawayDefaults.isThrowawayPlist("\(ns)music.\(uuid).plist.bak"))
    }

    /// What `cfprefsd` writes back after a run is swept by the next one, and nothing else is.
    func testTheSweepRemovesOnlyStaleThrowawayPlists() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("throwaway-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let ns = ThrowawayDefaults.namespace
        let stale = dir.appendingPathComponent("\(ns)music.\(uuid).plist")
        let fresh = dir.appendingPathComponent("\(ns)eq.\(UUID().uuidString).plist")
        let fixed = dir.appendingPathComponent("\(ns)queuerestore.plist")
        let foreign = dir.appendingPathComponent("io.tonebox.tests.fresh.plist")
        for url in [stale, fresh, fixed, foreign] {
            XCTAssertTrue(fm.createFile(atPath: url.path, contents: Data("{}".utf8)))
        }
        let old = Date().addingTimeInterval(-3 * 60 * 60)
        for url in [stale, fixed, foreign] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }

        let removed = ThrowawayDefaults.sweepStale(in: dir, olderThan: ThrowawayDefaults.staleAge)

        XCTAssertEqual(removed, 1)
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "a stale throwaway plist should go")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path), "a suite a running test may use must stay")
        XCTAssertTrue(fm.fileExists(atPath: fixed.path), "a fixed-name suite must stay")
        XCTAssertTrue(fm.fileExists(atPath: foreign.path), "another project's suite must stay")
    }

    /// What `cfprefsd` writes back after a run is an empty `{}` plist. That goes after a
    /// minute, while one holding data waits the full ``staleAge``.
    func testAnEmptyStubGoesSoonerThanASuiteWithData() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("throwaway-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        func plist(_ value: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        }
        let ns = ThrowawayDefaults.namespace
        let stub = dir.appendingPathComponent("\(ns)music.\(UUID().uuidString).plist")
        let live = dir.appendingPathComponent("\(ns)music.\(UUID().uuidString).plist")
        XCTAssertTrue(fm.createFile(atPath: stub.path, contents: try plist([:])))
        XCTAssertTrue(fm.createFile(atPath: live.path, contents: try plist(["queue": "a"])))
        let fiveMinutesAgo = Date().addingTimeInterval(-5 * 60)
        for url in [stub, live] {
            try fm.setAttributes([.modificationDate: fiveMinutesAgo], ofItemAtPath: url.path)
        }

        XCTAssertEqual(ThrowawayDefaults.sweepStale(in: dir, olderThan: ThrowawayDefaults.staleAge), 1)
        XCTAssertFalse(fm.fileExists(atPath: stub.path), "an empty stub a few minutes old should go")
        XCTAssertTrue(fm.fileExists(atPath: live.path), "a suite with data must wait the full stale age")
    }

    #if os(macOS)
    /// The stub `cfprefsd` writes after exit is removed by a cleaner that outlives the process.
    /// It deletes only throwaway plists, whatever it is handed.
    func testTheLateCleanerRemovesOnlyThrowawayPlists() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("throwaway-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let stub = dir.appendingPathComponent("\(ThrowawayDefaults.namespace)music.\(UUID().uuidString).plist")
        let other = dir.appendingPathComponent("io.tonebox.tests.fresh.plist")
        for url in [stub, other] {
            XCTAssertTrue(fm.createFile(atPath: url.path, contents: Data("{}".utf8)))
        }

        ThrowawayDefaults.removeLater([stub.path, other.path], after: 1)

        let deadline = Date().addingTimeInterval(10)
        while fm.fileExists(atPath: stub.path), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertFalse(fm.fileExists(atPath: stub.path), "the cleaner should delete the stub")
        XCTAssertTrue(fm.fileExists(atPath: other.path), "a path that is not a throwaway plist must survive")
    }
    #endif

    /// No test builds its own UUID-named suite. An internal task fixed one prefix and 57 more kept
    /// leaking (45,310 plists) because nothing stopped a new prefix. So this reads every test
    /// source in the repository and fails on a UUID-bearing string handed to
    /// `UserDefaults(suiteName:` or stored in anything called `suite…`. Route the
    /// name through `ThrowawayDefaults.name(_:)` instead.
    func testNoTestMintsItsOwnUUIDSuite() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // BatonSubsonicKitTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // BatonSubsonicKit
            .deletingLastPathComponent()   // Packages
            .deletingLastPathComponent()   // repository root
        let uuidLiteral = #""(?:[^"\\\n]|\\.)*\\\(UUID\("#
        let direct = try NSRegularExpression(pattern: #"UserDefaults\(suiteName:\s*"# + uuidLiteral)
        let stored = try NSRegularExpression(
            pattern: #"(?i)\b\w*suite\w*\s*(?::\s*String\s*)?=\s*"# + uuidLiteral)

        var scanned = 0
        var offences: [String] = []
        for file in try Self.testSources(under: repo) {
            scanned += 1
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                guard direct.firstMatch(in: line, range: range) != nil
                        || stored.firstMatch(in: line, range: range) != nil else { continue }
                let relative = file.path.replacingOccurrences(of: repo.path + "/", with: "")
                offences.append("\(relative):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }

        // 200-odd test files as of 2026-09-25: a count this low means a root moved, not that
        // the problem went away.
        XCTAssertGreaterThan(scanned, 150, "Scanned only \(scanned) test sources")
        XCTAssertEqual(offences, [], "\n" + offences.joined(separator: "\n")
            + "\n\nUse ThrowawayDefaults.name(\"<label>\") so the suite is removed at exit.")
    }

    /// Every `.swift` file under a test directory: the packages, both apps, the gateway and
    /// the parked watch app. This file is excluded, since it names the pattern it bans.
    private static func testSources(under repo: URL) throws -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        let packages = repo.appendingPathComponent("Packages")
        for entry in (try? fm.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)) ?? [] {
            roots.append(entry.appendingPathComponent("Tests"))
        }
        for path in ["app/Tests", "ios/Tests", "gateway/Tests", "watch"] {
            roots.append(repo.appendingPathComponent(path))
        }
        var found: [URL] = []
        for root in roots where fm.fileExists(atPath: root.path) {
            let files = fm.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "ThrowawayDefaultsTests.swift" }
            found += files ?? []
        }
        return found
    }

    // MARK: - The pool

    /// A name comes round again, and when it does the last test's keys are gone.
    func testAHandedOutSuiteStartsEmpty() throws {
        // The first test's defaults go away with it, which is what frees the name.
        let firstName: String = autoreleasepool {
            let first = ThrowawayDefaults.suite("empty")
            first.defaults.set("left over", forKey: "k")
            return first.name
        }
        var again: (name: String, defaults: UserDefaults)?
        for _ in 0..<(ThrowawayDefaults.poolLimit + 1) {
            let next: (name: String, defaults: UserDefaults) = autoreleasepool { ThrowawayDefaults.suite("empty") }
            XCTAssertNil(next.defaults.object(forKey: "k"), "\(next.name) was handed out holding a key")
            if next.name == firstName { again = next; break }
        }
        let reused = try XCTUnwrap(again, "\(firstName) never came round again: the pool is not reusing names")
        XCTAssertNil(reused.defaults.object(forKey: "k"))
        XCTAssertNil(UserDefaults(suiteName: firstName)?.object(forKey: "k"), "the wipe reaches every instance")
    }

    /// Suites alive at the same time are different suites, past the pool's base size, and a held
    /// suite is never emptied by a later handout.
    func testSuitesHeldAtTheSameTimeAreDistinct() {
        let held = (0..<(ThrowawayDefaults.poolSize + 4)).map { ThrowawayDefaults.suite("held-\($0)") }
        XCTAssertEqual(Set(held.map(\.name)).count, held.count, "two live handouts shared a suite")
        for (index, suite) in held.enumerated() { suite.defaults.set(index, forKey: "k") }

        for _ in 0..<(ThrowawayDefaults.poolLimit * 2) {
            let other = ThrowawayDefaults.suite("churn")
            XCTAssertFalse(held.contains { $0.name == other.name }, "a held suite was handed out again")
        }
        for (index, suite) in held.enumerated() {
            XCTAssertEqual(suite.defaults.integer(forKey: "k"), index, "\(suite.name) lost its key")
        }
    }

    /// `name(_:)` cannot be tracked, so a name is not handed out again for
    /// ``ThrowawayDefaults/poolSize`` handouts, even while most of the pool is held (the
    /// 2026-10-23 hosted run held all 64 names and emptied a running test's suite under it).
    func testANameIsNotReusedForPoolSizeHandoutsEvenWhenThePoolIsHeld() {
        let held = (0..<(ThrowawayDefaults.poolSize + 8)).map { ThrowawayDefaults.suite("held-\($0)") }
        let names = (0..<ThrowawayDefaults.poolSize).map { _ in ThrowawayDefaults.name("n") }
        XCTAssertEqual(Set(names).count, names.count, "a name came round within poolSize handouts")
        XCTAssertTrue(Set(names).isDisjoint(with: held.map(\.name)), "a held suite was handed out as a name")
    }

    /// With the pool full of held suites, a suite whose holder has just gone is reused before
    /// any held one, even though it was handed out moments ago (review of 1e407cef: the wait
    /// meant for `name(_:)` used to skip it and hand out a live suite instead).
    ///
    /// A small pool of its own, so filling it leaves the process's pool alone.
    func testAFullPoolReusesAReleasedSuiteBeforeAHeldOne() throws {
        let pool = ThrowawayDefaults.Pool(size: 4, limit: 8)
        var held: [(name: String, defaults: UserDefaults)?] = []
        autoreleasepool {
            held = (0..<8).map { _ in pool.checkOut("full", tracked: true) }
        }
        XCTAssertEqual(Set(held.compactMap { $0?.name }).count, 8)

        // Release the three most recent: all inside the wait.
        let releasedRange = 5..<8
        let released = Set(releasedRange.compactMap { held[$0]?.name })
        autoreleasepool { for index in releasedRange { held[index] = nil } }
        let stillHeld = Set(held.compactMap { $0?.name })

        var next: [(name: String, defaults: UserDefaults)] = []   // held, like the rest
        for _ in 0..<released.count {
            let suite = pool.checkOut("next", tracked: true)
            next.append(suite)
            XCTAssertTrue(released.contains(suite.name), "\(suite.name) is not one of the released suites")
            XCTAssertFalse(stillHeld.contains(suite.name), "a held suite was handed out while a released one was free")
        }
        XCTAssertEqual(pool.heldReuses, 0, "no handout should have reused a held suite")

        // Nothing free at all: the last resort reuses the oldest held suite, and counts it.
        let lastResort = pool.checkOut("last", tracked: true)
        XCTAssertEqual(lastResort.name, held[0]?.name, "the last resort should take the oldest held suite")
        XCTAssertEqual(pool.heldReuses, 1)
        withExtendedLifetime((held, next)) {}
    }

    /// Below the cap, too, a released `suite(_:)` name is reused rather than a new one made: the
    /// wait is only for `name(_:)`.
    func testBelowTheCapAReleasedSuiteIsReusedBeforeThePoolGrows() {
        let pool = ThrowawayDefaults.Pool(size: 4, limit: 8)
        var held: [(name: String, defaults: UserDefaults)?] = []
        autoreleasepool {
            held = (0..<4).map { _ in pool.checkOut("below", tracked: true) }
        }
        let releasedName = held[3]?.name
        autoreleasepool { held[3] = nil }

        let next = pool.checkOut("below", tracked: true)
        XCTAssertEqual(next.name, releasedName, "the pool grew instead of reusing the released suite")

        // A `name(_:)` handout still waits: the next handout grows the pool rather than take it.
        let named = pool.checkOut("named", tracked: false).name
        let after = pool.checkOut("after", tracked: true)
        XCTAssertNotEqual(after.name, named, "a name(_:) name came round inside the wait")
        withExtendedLifetime((held, next, after)) {}
    }

    /// A process makes a bounded number of suites however many it is asked for, which is the
    /// whole fix: each distinct suite costs `cfprefsd` an open file until the process exits.
    func testTheNumberOfDistinctSuitesIsBounded() {
        var names = Set<String>()
        for index in 0..<1_000 {
            names.insert(index.isMultiple(of: 2) ? ThrowawayDefaults.suite("b").name : ThrowawayDefaults.name("b"))
        }
        XCTAssertLessThanOrEqual(names.count, ThrowawayDefaults.poolLimit)
        XCTAssertTrue(names.allSatisfy { ThrowawayDefaults.isThrowawayPlist($0 + ".plist") }, "\(names)")
    }

    /// A throwaway suite is never the standard domain: under the test host that is a real one.
    func testASuiteIsNeverTheStandardDomain() {
        let key = "ThrowawayDefaultsTests.\(UUID().uuidString)"
        let suite = ThrowawayDefaults.suite("not-standard")
        XCTAssertFalse(suite.defaults === UserDefaults.standard)
        suite.defaults.set("x", forKey: key)
        XCTAssertNil(UserDefaults.standard.object(forKey: key), "a write to the suite reached .standard")
        XCTAssertFalse(ThrowawayDefaults.make("not-standard") === UserDefaults.standard)
    }

    /// The exit hook empties each suite this process made and deletes its file.
    ///
    /// The file is written by `cfprefsd`, not by this process, so its arrival is a
    /// precondition outside the code under test. It normally lands in milliseconds. On
    /// 2026-10-22 `cfprefsd` refused every write in the user domain for about eleven hours
    /// ("Path not accessible", loginwindow and other apps included), and a gate failed here.
    /// So the wait is long and ends on success, and if the file never comes the deletion is
    /// still proven, on a file this test writes itself, before the test reports a skip.
    func testRemoveAllDeletesTheSuitesThisProcessMade() throws {
        let fm = FileManager.default
        let (name, defaults) = ThrowawayDefaults.suite("guard")
        XCTAssertTrue(ThrowawayDefaults.isThrowawayPlist(name + ".plist"), name)
        defaults.set("x", forKey: "k")
        defaults.synchronize()
        let url = ThrowawayDefaults.plistURL(name, in: ThrowawayDefaults.preferencesDirectory)
        let start = Date()
        let deadline = start.addingTimeInterval(30)
        while !fm.fileExists(atPath: url.path), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let waited = String(format: "%.3f", Date().timeIntervalSince(start))

        if fm.fileExists(atPath: url.path) {
            print("ThrowawayDefaultsTests: cfprefsd wrote the suite in \(waited) s")
            ThrowawayDefaults.removeAll()
            XCTAssertFalse(fm.fileExists(atPath: url.path), "removeAll should delete the suite's file")
            XCTAssertNil(UserDefaults(suiteName: name)?.object(forKey: "k"))
            return
        }

        // cfprefsd never wrote it. Put the file there ourselves so the deletion is still tested.
        XCTAssertTrue(fm.createFile(atPath: url.path, contents: Data("{}".utf8)),
                      "could not stand in for cfprefsd at \(url.path)")
        ThrowawayDefaults.removeAll()
        XCTAssertFalse(fm.fileExists(atPath: url.path), "removeAll should delete the suite's file")
        throw XCTSkip("cfprefsd did not write the suite within \(waited) s; removeAll deleted a "
            + "file this test wrote instead. Check `log show --predicate 'process == \"cfprefsd\"'` "
            + "for \"rejecting write\".")
    }
}
