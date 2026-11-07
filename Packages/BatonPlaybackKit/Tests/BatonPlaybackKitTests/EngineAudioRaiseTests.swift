import AVFoundation
import BatonSubsonicModels
import XCTest
@testable import BatonPlaybackKit

/// The engine's two AVFAudio calls that report failure by raising an Objective-C exception
///
///
/// A raise that unwinds through Swift leaves the main thread's concurrency state pointing at a
/// dead frame, and the process dies later somewhere unrelated (see `ObjCException`). A deck's
/// `play()` raises "player did not see an IO cycle." when the device never rendered, which an
/// `isRunning` check cannot see; the meter's `installTap` raises on an occupied bus or a bad
/// format. Both have to be caught at the call and leave the pipeline in a state that recovers.
@MainActor
final class EngineAudioRaiseTests: XCTestCase {

    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
                                       channels: 2, interleaved: false)!

    private func makePipeline() throws -> EngineAudioPipeline {
        try EngineAudioPipeline(outputMode: .offline(format: format, maxFrames: 4096))
    }

    override func tearDown() {
        EngineAudioPipeline.playNodeOverride = nil
        super.tearDown()
    }

    /// A deck whose `play()` raised is refused, not torn down: the engine and what was
    /// scheduled are kept, so the playhead stall recovery (an unconditional, cold I/O restart
    /// that re-anchors at the playhead) has the audio and the position to resume from. And
    /// the refusal is not sticky: the next play that does not raise plays.
    func testADeckPlayThatRaisesIsRefusedWithItsScheduledAudioKept() async throws {
        let pipeline = try makePipeline()
        defer { pipeline.shutdown() }
        pipeline.prepareDeck(.a, format: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        buffer.frameLength = 44_100
        pipeline.schedule(buffer, on: .a)

        EngineAudioPipeline.playNodeOverride = { _ in
            NSException(name: .internalInconsistencyException,
                        reason: "player did not see an IO cycle.").raise()
        }
        pipeline.play(.a)

        XCTAssertFalse(pipeline.nodeForTesting(.a).isPlaying, "a deck whose play() raised reads as playing")
        XCTAssertEqual(pipeline.aheadSeconds(on: .a), 1, accuracy: 0.001,
                       "the raise threw away the scheduled audio the recovery resumes from")
        await Task.yield()
        MainActor.assertIsolated("the main actor's executor record was left corrupt")

        EngineAudioPipeline.playNodeOverride = nil
        pipeline.play(.a)
        XCTAssertTrue(pipeline.nodeForTesting(.a).isPlaying, "the next play after a raise did not play")
    }

    /// The user path behind the deck raise: pause partway through a song, come back, resume,
    /// and the deck's `play()` raises (the likeliest real case is after sleep or a device
    /// change). The playhead has to hold where the pause left it. Clearing the scheduling on
    /// the raise, with nothing re-anchoring, read the clock as 0:00, and the stall recovery
    /// then restarted the song from the top (review of 9a5a0717).
    func testAResumeWhosePlayRaisesKeepsThePlayheadWhereThePauseLeftIt() async throws {
        let server = try EngineHTTPServer(payload: EngineTestSignals.sineWAV(frequency: 440, seconds: 30))
        let pipeline = try makePipeline()
        let engine = EnginePlaybackController(pipeline: pipeline)
        defer { engine.stop(); pipeline.shutdown(); server.stop() }
        let song = NavidromeSong(id: "1", title: "T1", artist: "A", album: nil, duration: 30, coverArtID: nil)
        engine.play(.init(id: "1", url: server.url, duration: 30, song: song, supportsTimeOffset: false),
                    atTime: 0, autoplay: true)
        let deadline = Date().addingTimeInterval(15)
        while engine.state != .playing || pipeline.aheadSeconds(on: .a) < 3 {
            guard Date() < deadline else { return XCTFail("never started playing (state: \(engine.state))") }
            try await Task.sleep(for: .milliseconds(50))
        }

        // Play two seconds, then let the 4 Hz clock read them.
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
        for _ in 0..<(2 * 44_100 / 1024) { _ = try pipeline.renderOffline(frames: 1024, into: block) }
        try await Task.sleep(for: .milliseconds(400))
        let before = engine.currentTime
        XCTAssertGreaterThan(before, 1.5, "precondition: the playhead moved before the pause")

        engine.pause()
        try await Task.sleep(for: .milliseconds(400))
        EngineAudioPipeline.playNodeOverride = { _ in
            NSException(name: .internalInconsistencyException,
                        reason: "player did not see an IO cycle.").raise()
        }
        engine.resume()
        try await Task.sleep(for: .milliseconds(800))   // several clock ticks

        XCTAssertEqual(engine.currentTime, before, accuracy: 0.25,
                       "a resume whose play() raised moved the playhead from \(before)s to \(engine.currentTime)s")
        XCTAssertGreaterThan(pipeline.aheadSeconds(on: .a), 0,
                             "the queued audio was thrown away, so recovery has nothing to resume from")
    }

    /// A real raise: AVFAudio refuses a second tap on a bus. Metering stays off rather than
    /// half on, playback is untouched (a meter is not worth the music), and a later start can
    /// succeed once the bus is free.
    func testAMeterTapThatRaisesLeavesMeteringOffAndPlaybackRunning() async throws {
        let pipeline = try makePipeline()
        defer { pipeline.shutdown() }
        pipeline.occupyMeterBusForTesting()

        pipeline.startMetering(into: LevelSnapshot())

        XCTAssertFalse(pipeline.isMeteringForTesting, "a tap that raised must not leave metering marked on")
        XCTAssertTrue(pipeline.isEngineRunningForTesting, "a meter that would not attach stopped the music")
        await Task.yield()
        MainActor.assertIsolated("the main actor's executor record was left corrupt")

        pipeline.freeMeterBusForTesting()
        pipeline.startMetering(into: LevelSnapshot())
        XCTAssertTrue(pipeline.isMeteringForTesting, "metering could not start again once the bus was free")
    }
}
