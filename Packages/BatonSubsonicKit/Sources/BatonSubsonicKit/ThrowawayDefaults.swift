import Foundation

/// A `UserDefaults` suite for one test, gone once the test process is.
///
/// Every test that wanted isolated defaults minted `io.tonebox.tests.<label>.<UUID>` and
/// walked away, and so did three production fallbacks that run under XCTest
/// (`StreamingPlaybackController`, `MusicEqualizer`, `RemoteMemoryStore`), once per call.
/// By 2026-09-24 that was 20,262 plists in `~/Library/Preferences`.
///
/// Clearing the domain is not enough, which is why the tests that did clean up leaked just
/// the same. `removePersistentDomain(forName:)` empties the domain and leaves the file, and
/// `cfprefsd` writes an empty `{}` plist back about ten seconds *after* the process has
/// exited, whatever order the process cleared keys, synchronized and deleted in (measured
/// 2026-09-25; five orderings tried, every one left a stub). A delete made after that rewrite
/// sticks. So cleanup happens in three places:
///
/// - at exit, each suite this process made is emptied and its file deleted, which removes
///   everything with data in it;
/// - also at exit, on macOS, a detached cleaner waits ``lateCleanupDelay`` and deletes the same
///   files again, which removes the stub `cfprefsd` writes after the process is gone; and
/// - the first time a process asks for a suite, every file in this namespace past its stale
///   age is removed, which catches anything a killed process never got to clean up.
///
/// **A pool, not a suite per call.** `cfprefsd` keeps every distinct suite a
/// process has opened as a source with an open file, for as long as that process lives. The
/// app-hosted Mac suite runs 3,500 tests in one long-lived host, and a fresh suite per call
/// took the user `cfprefsd` from 15 open files to 516 about 85 seconds in, after which it
/// refused preference writes for every app on the Mac until it was restarted. So a process
/// hands out at most ``poolLimit`` names, `<namespace>pool<NN>.<process UUID>`, and empties a
/// name every time it hands it out, so a test still starts from nothing:
///
/// A name is *held* while the defaults its last ``suite(_:)`` handout returned are still alive
/// (a controller under test, a host singleton, a static), and *free* otherwise. A ``name(_:)``
/// caller opens the suite itself and cannot be tracked, so its name counts as free at once and
/// is protected by a wait instead: it is not handed out again for ``poolSize`` handouts. A free
/// name from ``suite(_:)`` needs no wait, since nothing holds it. Each handout takes, in order:
///
/// 1. the least recently handed-out free name, if it came from ``suite(_:)`` or is past the wait;
/// 2. a new name, while the pool is under ``poolLimit``;
/// 3. only then, as a last resort, the least recently handed-out held name. That shares a live
///    suite with whatever still holds it, so each such handout prints one line to stderr naming
///    the suite, this handout's number, and the label and number of the handout that still holds
///    it, which is the object to look for if a later test flakes. The total is printed again at
///    exit. It does not stop the run: the full hosted run fills the pool.
///
/// Measured over the whole hosted `BatonTests` bundle on 2026-10-23 (1,762 tests): the pool
/// filled after 238 handouts with 120 of its 128 names still held, mostly by objects under test
/// that outlive their tests. The user `cfprefsd` peaked at 63 open files, against 516 before.
///
/// The label no longer appears in the name. The UUID is the process's, so two test processes
/// running side by side never share a name.
///
/// The sweep only touches ``namespace`` plus a UUID, so it cannot remove a fixed-name suite,
/// another project's test suite, or a suite a concurrent test run is still using.
public enum ThrowawayDefaults {
    /// Every throwaway suite's name starts with this.
    public static let namespace = "io.tonebox.tests.baton."

    /// Names a process cycles through while some are free. Distinct suites cost `cfprefsd` an
    /// open file each for the life of the process, so this is that cost per test process.
    public static let poolSize = 32

    /// The most names a process ever makes, reached only when many suites are alive at once.
    public static let poolLimit = 128

    /// Older than this, a throwaway suite belongs to a test process that has finished. The
    /// longest run that uses them (the UI suite) is about 40 minutes.
    public static let staleAge: TimeInterval = 2 * 60 * 60

    /// An empty `{}` plist has nothing a running test could lose, and it is exactly what
    /// `cfprefsd` leaves after a run, so it goes much sooner.
    public static let emptyStaleAge: TimeInterval = 60

    /// How long the exit cleaner waits before its second delete: well past the roughly ten
    /// seconds `cfprefsd` takes to write its stub.
    public static let lateCleanupDelay: TimeInterval = 30

    /// An empty suite from the pool, and its name. `label` is kept for the call sites' sake and
    /// no longer reaches the name.
    public static func suite(_ label: String) -> (name: String, defaults: UserDefaults) {
        pool.checkOut(label, tracked: true)
    }

    /// An empty, registered suite *name* from the pool, for a test that opens the suite itself,
    /// often more than once to stand in for a relaunch. Cleanup works by name, so opening it any
    /// number of times, or clearing it in a teardown, changes nothing.
    public static func name(_ label: String) -> String {
        pool.checkOut(label, tracked: false).name
    }

    /// ``suite(_:)`` for a caller that only needs the defaults.
    public static func make(_ label: String) -> UserDefaults {
        suite(label).defaults
    }

    /// The suite called `name`. A throwaway suite never falls back to `.standard`: under the
    /// test host that is a real preferences domain, and a test writing it is the defect this
    /// type exists to prevent.
    static func open(_ name: String) -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: name) else {
            preconditionFailure("ThrowawayDefaults: UserDefaults(suiteName: \"\(name)\") returned nil")
        }
        return defaults
    }

    /// How many handouts so far this process had to reuse a held name (step 3 above).
    static var heldReuseCount: Int { pool.heldReuses }

    /// Empty and delete every suite this process made. Registered with `atexit`.
    public static func removeAll() {
        let heldReuses = pool.reset()
        if heldReuses > 0 {
            FileHandle.standardError.write(Data(("ThrowawayDefaults: \(heldReuses) handout(s) reused a suite "
                + "something still held, because the pool was full of held suites.\n").utf8))
        }
        let names = registry.drain()
        var paths: [String] = []
        for name in names {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            let url = plistURL(name, in: preferencesDirectory)
            try? FileManager.default.removeItem(at: url)
            paths.append(url.path)
        }
        removeLater(paths, after: lateCleanupDelay)
    }

    /// Delete `paths` again after `delay`, from a process that outlives this one. Only
    /// throwaway plists are passed, and `rm -f` on a path already gone is a no-op.
    static func removeLater(_ paths: [String], after delay: TimeInterval) {
        #if os(macOS)
        let owned = paths.filter { isThrowawayPlist(URL(fileURLWithPath: $0).lastPathComponent) }
        guard !owned.isEmpty else { return }
        let script = "trap '' HUP INT TERM; sleep \(Int(delay.rounded(.up))); rm -f -- \"$@\""
        // Batched so one very busy run never meets the argument-size limit.
        for start in stride(from: 0, to: owned.count, by: 500) {
            let batch = Array(owned[start..<min(start + 500, owned.count)])
            let cleaner = Process()
            cleaner.executableURL = URL(fileURLWithPath: "/bin/sh")
            cleaner.arguments = ["-c", script, "throwaway-defaults-cleaner"] + batch
            cleaner.standardInput = FileHandle.nullDevice
            cleaner.standardOutput = FileHandle.nullDevice
            cleaner.standardError = FileHandle.nullDevice
            try? cleaner.run()
        }
        #endif
    }

    /// Remove every throwaway plist in `directory` last modified before `now - age`, and
    /// return how many went.
    @discardableResult
    public static func sweepStale(in directory: URL, olderThan age: TimeInterval,
                                  now: Date = Date()) -> Int {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        var removed = 0
        for file in names where isThrowawayPlist(file) {
            let url = directory.appendingPathComponent(file)
            guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date else { continue }
            let threshold = isEmptyPlist(url) ? min(age, emptyStaleAge) : age
            guard now.timeIntervalSince(modified) > threshold else { continue }
            if (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// True for a plist holding an empty dictionary, which is what `cfprefsd` writes back.
    static func isEmptyPlist(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url), data.count <= 256,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else { return false }
        return (plist as? [String: Any])?.isEmpty == true
    }

    /// `<namespace><label>.<UUID>.plist`, and nothing else.
    static func isThrowawayPlist(_ file: String) -> Bool {
        guard file.hasPrefix(namespace), file.hasSuffix(".plist") else { return false }
        let stem = file.dropLast(".plist".count)
        guard stem.count > namespace.count + 37 else { return false }
        return UUID(uuidString: String(stem.suffix(36))) != nil && stem.dropLast(36).hasSuffix(".")
    }

    static var preferencesDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    static func plistURL(_ name: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(name).plist")
    }

    private static let registry = Registry()
    private static let pool = Pool()

    /// The names this process hands out. See the type's documentation for the policy.
    ///
    /// The process has one, ``pool``. A test makes its own small one, with its own UUID in its
    /// names, so it can fill a pool without resetting the one the rest of the process is using.
    final class Pool: @unchecked Sendable {
        private struct Slot {
            let name: String
            weak var holder: UserDefaults?
            var lastHandout: UInt64
            /// Whether the last handout was ``ThrowawayDefaults/name(_:)``, which nothing tracks.
            var untracked: Bool
            /// The last handout's label, so a held reuse can say who holds the suite.
            var label: String
        }

        private let size: Int
        private let limit: Int
        private let lock = NSLock()
        private let process = UUID().uuidString
        private var slots: [Slot] = []
        private var handouts: UInt64 = 0
        private var heldReuseTotal = 0

        init(size: Int = ThrowawayDefaults.poolSize, limit: Int = ThrowawayDefaults.poolLimit) {
            self.size = size
            self.limit = limit
        }

        var heldReuses: Int {
            lock.lock()
            defer { lock.unlock() }
            return heldReuseTotal
        }

        func checkOut(_ label: String, tracked: Bool) -> (name: String, defaults: UserDefaults) {
            lock.lock()
            defer { lock.unlock() }
            handouts += 1
            let index = choose(for: label)
            let name = slots[index].name
            // Empty it before anyone sees it: the last holder's keys must not reach this one.
            ThrowawayDefaults.open(name).removePersistentDomain(forName: name)
            let defaults = ThrowawayDefaults.open(name)
            slots[index].holder = tracked ? defaults : nil
            slots[index].lastHandout = handouts
            slots[index].untracked = !tracked
            slots[index].label = label
            return (name, defaults)
        }

        /// Forget every name, so the next handout registers its name again, and return the
        /// held-reuse count, which starts again from zero. Called by `removeAll`, which deletes
        /// the files.
        func reset() -> Int {
            lock.lock()
            defer { lock.unlock() }
            slots.removeAll()
            let count = heldReuseTotal
            heldReuseTotal = 0
            return count
        }

        private func choose(for label: String) -> Int {
            if slots.count < size { return add() }
            // 1. Free: a released `suite(_:)` name at once, since its holder is gone, and a
            //    `name(_:)` name only past the wait, so its caller's suite is never emptied under
            //    it by the next few handouts, however many are held.
            let settled = handouts - UInt64(size)
            if let free = oldest(where: { $0.holder == nil && (!$0.untracked || $0.lastHandout <= settled) }) {
                return free
            }
            // 2. A new name.
            if slots.count < limit {
                if slots.count.isMultiple(of: 16) { report("grew to \(slots.count + 1) names") }
                return add()
            }
            // 3. Last resort: a held name, counted and traced to the handout that holds it.
            if let held = oldest(where: { $0.holder != nil }) {
                heldReuseTotal += 1
                let slot = slots[held]
                FileHandle.standardError.write(Data(("ThrowawayDefaults: handout \(handouts) (\(label)) "
                    + "reused \(slot.name), still held by handout \(slot.lastHandout) (\(slot.label))\n").utf8))
                return held
            }
            // Only recent `name(_:)` names are left, which 128 names and a 32-handout wait cannot
            // reach; take the oldest rather than fail.
            return oldest(where: { _ in true })!
        }

        private func report(_ what: String) {
            let held = slots.filter { $0.holder != nil }.count
            FileHandle.standardError.write(Data(
                "ThrowawayDefaults: the pool \(what) (\(held) held, \(handouts) handouts)\n".utf8))
        }

        private func add() -> Int {
            let number = slots.count < 10 ? "0\(slots.count)" : "\(slots.count)"
            let name = "\(ThrowawayDefaults.namespace)pool\(number).\(process)"
            ThrowawayDefaults.registry.register(name)
            slots.append(Slot(name: name, holder: nil, lastHandout: 0, untracked: false, label: ""))
            return slots.count - 1
        }

        private func oldest(where include: (Slot) -> Bool) -> Int? {
            slots.indices.filter { include(slots[$0]) }.min { slots[$0].lastHandout < slots[$1].lastHandout }
        }
    }

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        private var started = false

        func register(_ name: String) {
            lock.lock()
            let first = !started
            started = true
            names.append(name)
            lock.unlock()
            guard first else { return }
            atexit { ThrowawayDefaults.removeAll() }
            ThrowawayDefaults.sweepStale(in: ThrowawayDefaults.preferencesDirectory,
                                         olderThan: ThrowawayDefaults.staleAge)
        }

        func drain() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let taken = names
            names.removeAll()
            return taken
        }
    }
}
