import BatonObjCExceptions
import Foundation

/// Catches an Objective-C exception at the call that raised it, before it can unwind through
/// Swift.
///
/// **Why this exists (Mac 0.20.16, the Go menu crash).** `AVAudioPlayerNode.play()` reports a
/// failure by raising, for example "player did not see an IO cycle." when the output device
/// never rendered. Swift has no unwinding for that. When the raise happens inside a task on the
/// main actor, AppKit's run loop catches it far above the task's frames, logs it and carries
/// on, and Swift concurrency's record of the job running on the main thread is left pointing at
/// a stack frame that no longer exists. The next isolation check on the main thread reads that
/// dead record and crashes (`EXC_BAD_ACCESS` at 0x1e in `swift_task_isCurrentExecutor`), tens of
/// seconds later and somewhere unrelated, which in 0.20.16 was the Go menu's body.
public enum ObjCException {
    /// Runs `body` and returns the exception it raised, or nil. Keep `body` to the one call
    /// that can raise.
    public static func catching(_ body: () -> Void) -> NSException? {
        batonCatchObjCException(body)
    }
}

extension ObjCException {
    /// An Objective-C exception, caught by `throwing` and handed on as a Swift error.
    public struct Raised: Error, LocalizedError {
        public let name: String
        public let reason: String
        public var errorDescription: String? { reason }
    }

    /// Runs `body` and throws the exception it raised as `Raised`. For a call that sits inside
    /// a `do` block whose `catch` already knows how to fail cleanly. Keep `body` to the one
    /// call that can raise.
    public static func throwing(_ body: () -> Void) throws {
        guard let raised = catching(body) else { return }
        throw Raised(name: raised.name.rawValue, reason: raised.reason ?? "no reason given")
    }
}
