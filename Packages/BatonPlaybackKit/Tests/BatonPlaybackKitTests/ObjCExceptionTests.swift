import AVFoundation
import BatonPlaybackKit
import XCTest

/// The Mac 0.20.16 crash, without the app host: AVFAudio raising inside a main-actor task.
///
/// `AVAudioPlayerNode.play()` raised "player did not see an IO cycle." inside the MCP speak
/// tool's task. Uncaught, the raise unwound past the task and left the main thread's executor
/// record dead, and the next isolation check crashed at 0x1e. `ObjCException.catching` has to
/// stop the raise at the call, and the main actor has to be sound afterwards.
@MainActor
final class ObjCExceptionTests: XCTestCase {

    func testABodyThatReturnsNormallyReportsNoException() {
        var ran = false
        XCTAssertNil(ObjCException.catching { ran = true })
        XCTAssertTrue(ran)
    }

    /// A real AVFAudio raise: a player node attached to no engine refuses `play()` by raising,
    /// the same reporting channel as the IO-cycle failure, so no output device is needed.
    func testARealPlayerNodeRaiseIsCaughtInsideAMainActorTask() async {
        let node = AVAudioPlayerNode()
        let raised = ObjCException.catching { node.play() }
        XCTAssertNotNil(raised, "an unattached node's play() should raise; if AVFAudio stops raising here, this test no longer proves anything")

        // The checks that crashed 0.20.16, across a suspension so a fresh job runs too.
        MainActor.assertIsolated("the main actor's executor record was left corrupt")
        await Task.yield()
        MainActor.assertIsolated("the main actor's executor record was left corrupt")
    }

    func testTheIOCycleRaiseIsReturnedWithItsReason() async {
        let raised = ObjCException.catching {
            NSException(name: .internalInconsistencyException,
                        reason: "player did not see an IO cycle.").raise()
        }
        XCTAssertEqual(raised?.reason, "player did not see an IO cycle.")
        await Task.yield()
        MainActor.assertIsolated()
    }

    /// The form `VoiceInput` uses: a raise comes back as a thrown error the caller's existing
    /// `catch` handles. A real one: AVFAudio refuses a second tap on the same bus.
    func testARealTapRaiseComesBackAsAThrownErrorWithItsReason() async {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(mixer, to: engine.mainMixerNode, format: nil)
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable _, _ in }
        defer { mixer.removeTap(onBus: 0) }

        XCTAssertThrowsError(try ObjCException.throwing {
            mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable _, _ in }
        }) { error in
            XCTAssertFalse((error as? ObjCException.Raised)?.reason.isEmpty ?? true,
                           "the thrown error should carry AVFAudio's reason")
        }
        await Task.yield()
        MainActor.assertIsolated()
    }

    func testABodyThatReturnsNormallyDoesNotThrow() {
        XCTAssertNoThrow(try ObjCException.throwing {})
    }
}
