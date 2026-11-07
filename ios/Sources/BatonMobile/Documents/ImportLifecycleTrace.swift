import Foundation
import OSLog

/// Local, content-free evidence for an internal task. Ordinary release builds are silent.
/// No URL, document, error, server, account or device identifier enters a trace entry.
@MainActor
enum ImportLifecycleTrace {
    enum Event: String {
        case activation, inboxUnavailable, inboxEmpty, inboxClaimed, restored, offered
        case pendingChanged, pendingCleared, completionAccepted, completionIgnored
        case rootAppeared, rootDisappeared, screenAppeared, screenDisappeared
        case readStarted, readReady, readFailed, readCancelled, cancelTapped, submissionCompleted
        case reconcileIdle, reconcileWait, reconcileCloseOthers, reconcileShow
        case bindingEndImport, bindingKeepImport, bindingMarkNotes, bindingNothing
        case linkReceived, webLinkReceived, linkParsed, linkIgnored, shareOffered
        case sharePresenterUpdated, shareWindowAttached, shareWindowMismatch
        case sharePresentationStarted, sharePresentationCompleted, shareDismissed
        case sharePresenterTornDown, shareBrowserRequested, shareBrowserAccepted, shareBrowserRejected
    }

    struct Flags: OptionSet, Equatable {
        let rawValue: UInt16
        static let pending = Self(rawValue: 1 << 0)
        static let active = Self(rawValue: 1 << 1)
        static let gate = Self(rawValue: 1 << 2)
        static let otherPresentation = Self(rawValue: 1 << 3)
        static let shown = Self(rawValue: 1 << 4)
        static let appeared = Self(rawValue: 1 << 5)
        static let previouslyShown = Self(rawValue: 1 << 6)
        static let previouslyAppeared = Self(rawValue: 1 << 7)
        static let sourcePending = Self(rawValue: 1 << 8)
        static let windowAttached = Self(rawValue: 1 << 9)
    }

    struct Entry: Equatable {
        var event: Event
        var generation: Int
        var flags: Flags = []
        var line: String { "import-lifecycle event=\(event.rawValue) generation=\(generation) flags=\(flags.rawValue)" }
    }

    private static let log = Logger(subsystem: "io.tonebox.baton", category: "ImportLifecycle")
    private static var lastReconciliation: Entry?

    static var isEnabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["BATON_DEBUG_IMPORT_LIFECYCLE"] == "1" { return true }
        #endif
        return internalFlagEnabled(Bundle.main.object(forInfoDictionaryKey: "BatonImportDiagnostics") as? String)
    }

    static func internalFlagEnabled(_ value: String?) -> Bool {
        value?.caseInsensitiveCompare("YES") == .orderedSame
    }

    static func record(_ event: Event, generation: Int = -1, flags: Flags = []) {
        guard isEnabled else { return }
        emit(Entry(event: event, generation: generation, flags: flags))
    }

    /// Repeated 400ms watch ticks with identical state produce one entry, not a log stream.
    static func reconcile<Item>(_ step: PendingPresentation<Item>.Step, generation: Int,
                                situation: PendingPresentation<Item>.Situation,
                                before: PendingPresentation<Item>, after: PendingPresentation<Item>) {
        guard isEnabled else { return }
        let entry = reconciliation(step, generation: generation, situation: situation, before: before, after: after)
        guard entry != lastReconciliation else { return }
        lastReconciliation = entry
        emit(entry)
    }

    static func reconciliation<Item>(_ step: PendingPresentation<Item>.Step, generation: Int,
                                     situation: PendingPresentation<Item>.Situation,
                                     before: PendingPresentation<Item>, after: PendingPresentation<Item>) -> Entry {
        let event: Event
        switch step {
        case .idle: event = .reconcileIdle
        case .wait: event = .reconcileWait
        case .closeOthers: event = .reconcileCloseOthers
        case .show: event = .reconcileShow
        }
        var flags: Flags = []
        if situation.pending != nil { flags.insert(.pending) }
        if situation.isActive { flags.insert(.active) }
        if situation.waitsForGate { flags.insert(.gate) }
        if situation.otherPresentationUp { flags.insert(.otherPresentation) }
        if after.shown != nil { flags.insert(.shown) }
        if after.appeared { flags.insert(.appeared) }
        if before.shown != nil { flags.insert(.previouslyShown) }
        if before.appeared { flags.insert(.previouslyAppeared) }
        return Entry(event: event, generation: generation, flags: flags)
    }

    private static func emit(_ entry: Entry) {
        log.notice("\(entry.line, privacy: .public)")
    }
}
