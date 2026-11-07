import AVFoundation
import XCTest
@testable import Baton

/// The end of an utterance must be reported, or the speaking session never ends.
///
/// **Written after a real failure, found by listening.** The routing rewrite moved speech onto
/// its own `AVAudioEngine`, and the whole existing speech suite (27 tests) stayed green — none
/// of it plays audio, so none of it could see that the completion callback stopped arriving.
/// The HUD sat at `0:00` with a Play button after a summary had been heard, and because
/// `endSession()` never ran, the **ducked music volume was never restored**: the library sat at
/// 20% indefinitely. That is a worse bug than the routing gap it was fixing.
///
/// This drives real audio through the real graph, because that is the only thing that would
/// have caught it.
@MainActor
final class SpeechCompletionTests: XCTestCase {

    private func toneWAV(seconds: Double, sampleRate: Double = 22_050) throws -> Data {
        let frames = Int(seconds * sampleRate)
        var samples = [Int16](repeating: 0, count: frames)
        for i in 0 ..< frames {
            samples[i] = Int16(8_000 * sin(2 * .pi * 440 * Double(i) / sampleRate))
        }
        var data = Data()
        func le(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let payload = UInt32(frames * 2)
        data.append(contentsOf: Array("RIFF".utf8)); le(36 + payload)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); le(16); le16(1); le16(1)
        le(UInt32(sampleRate)); le(UInt32(sampleRate) * 2); le16(2); le16(16)
        data.append(contentsOf: Array("data".utf8)); le(payload)
        samples.withUnsafeBufferPointer { data.append(contentsOf: UnsafeRawBufferPointer($0)) }
        return data
    }

    /// A clip that plays out must call `onFinish`.
    ///
    /// Skips when there is no usable output device — an engine with nowhere to render cannot
    /// play a buffer to its end, and that is not measurable rather than broken. It does *not*
    /// skip on a missed callback: that is the regression.
    func testAClipThatPlaysOutReportsFinished() async throws {
        try XCTSkipIf(AudioOutputDevices.defaultOutputDeviceID() == 0,
                      "no output device — a clip cannot play out here")

        let player = SpeechAudioPlayer()
        var finished = 0
        player.onFinish = { finished += 1 }

        try player.load(data: try toneWAV(seconds: 0.4))
        player.play()

        let deadline = Date().addingTimeInterval(8)
        while finished == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        player.unload()

        XCTAssertEqual(finished, 1,
                       "the clip never reported finishing — the speaking session would never end, and a ducked music volume would never be restored")
    }

    /// The playhead has to advance while a clip plays, or the HUD sits at 0:00 forever.
    func testThePlayheadAdvancesWhilePlaying() async throws {
        try XCTSkipIf(AudioOutputDevices.defaultOutputDeviceID() == 0,
                      "no output device — nothing will render here")

        let player = SpeechAudioPlayer()
        try player.load(data: try toneWAV(seconds: 2.0))
        player.play()

        var moved = false
        let deadline = Date().addingTimeInterval(5)
        while !moved, Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            moved = player.currentTime > 0.05
        }
        player.unload()

        XCTAssertTrue(moved, "the playhead never advanced — the HUD progress bar and the word highlight both read this")
    }

    /// The whole session, through the engine the app actually uses: speaking ends by itself.
    ///
    /// `isSpeaking` staying true is what holds the audio-focus duck open, so this is the
    /// assertion that corresponds to the symptom actually observed — music stuck quiet.
    func testTheSpeakingSessionEndsOnItsOwn() async throws {
        try XCTSkipIf(AudioOutputDevices.defaultOutputDeviceID() == 0,
                      "no output device — a clip cannot play out here")

        let engine = SpeechPlaybackEngine()
        engine.play(data: try toneWAV(seconds: 0.4))
        XCTAssertTrue(engine.isSpeaking, "playing a clip should start a speaking session")

        let deadline = Date().addingTimeInterval(8)
        while engine.isSpeaking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        defer { engine.cancel() }

        XCTAssertFalse(engine.isSpeaking,
                       "the speaking session never ended by itself — the music duck is released by endSession(), so the library would stay at the ducked volume indefinitely")
    }

    private final class CountingDuck: SpeechDucking {
        var begins = 0
        var ends = 0
        func beginSpeechDuck() { begins += 1 }
        func endSpeechDuck() { ends += 1 }
    }

    private struct NoOutputDevice: Error {}

    /// An engine that cannot start (no usable output device) must still end the utterance, or the
    /// session never ends: the music stays ducked and every later summary queues behind a clip
    /// that will never play, until the user finds Stop. Needs no device:
    /// the start is made to fail.
    func testAnEngineThatCannotStartStillEndsTheSessionAndReleasesTheDuck() async throws {
        SpeechAudioPlayer.startEngineOverride = { _ in throw NoOutputDevice() }
        defer { SpeechAudioPlayer.startEngineOverride = nil }

        let engine = SpeechPlaybackEngine()
        let duck = CountingDuck()
        engine.ducking = duck
        defer { engine.cancel() }
        engine.play(.file(try BatonMCPSpeakTools.writeTemp(try toneWAV(seconds: 0.4))), text: "first")
        engine.play(.file(try BatonMCPSpeakTools.writeTemp(try toneWAV(seconds: 0.4))), text: "second")
        XCTAssertEqual(duck.begins, 1, "speaking ducks the music")

        let deadline = Date().addingTimeInterval(3)
        while engine.isSpeaking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(engine.isSpeaking, "a clip that could not start held the speaking session open")
        XCTAssertEqual(engine.queuedCount, 0, "the summary queued behind it never got its turn")
        XCTAssertEqual(duck.ends, duck.begins, "the music stayed ducked")
    }

    /// The Mac 0.20.16 crash. With the graph running but the output device not rendering,
    /// `AVAudioPlayerNode.play()` raises "player did not see an IO cycle." rather than returning.
    /// The owner's logs show it raised inside the MCP speak tool's main-actor task; AppKit caught
    /// it in the run loop, and about 150 ms later the next isolation check on the main thread (the
    /// Go menu's body) crashed at 0x1e in `swift_task_isCurrentExecutor`, because the raise had
    /// unwound past the job without Swift concurrency clearing its record of it.
    ///
    /// This test runs inside a main-actor job too, so before the fix the raise escaped through
    /// it. After it, the raise is caught at the call, the clip ends as unplayable (session over,
    /// duck released, queue drained), and an isolation check afterwards still works.
    func testAPlayerThatRaisesOnPlayEndsTheSessionAndLeavesTheMainActorSound() async throws {
        try XCTSkipIf(AudioOutputDevices.defaultOutputDeviceID() == 0,
                      "no output device: the raise only happens once the graph is running")
        SpeechAudioPlayer.playNodeOverride = { _ in
            NSException(name: .internalInconsistencyException,
                        reason: "player did not see an IO cycle.").raise()
        }
        defer { SpeechAudioPlayer.playNodeOverride = nil }

        let engine = SpeechPlaybackEngine()
        let duck = CountingDuck()
        engine.ducking = duck
        defer { engine.cancel() }
        engine.play(.file(try BatonMCPSpeakTools.writeTemp(try toneWAV(seconds: 0.4))), text: "first")
        engine.play(.file(try BatonMCPSpeakTools.writeTemp(try toneWAV(seconds: 0.4))), text: "second")

        let deadline = Date().addingTimeInterval(3)
        while engine.isSpeaking, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(engine.isSpeaking, "a clip whose player raised held the speaking session open")
        XCTAssertEqual(engine.queuedCount, 0, "the summary queued behind it never got its turn")
        XCTAssertEqual(duck.ends, duck.begins, "the music stayed ducked")
        // The check the Go menu's body made when 0.20.16 crashed.
        MainActor.assertIsolated("the main actor's executor record was left corrupt")
        await Task.yield()
        MainActor.assertIsolated("the main actor's executor record was left corrupt")
    }

    /// After the player raises, the engine must be stopped on the spot, so the next clip starts
    /// it cold. Left running, it reported `isRunning` with a device that rendered nothing; on
    /// Bluetooth the 25 s linger kept it, and the next clip reused it warm, skipped the warm-up
    /// and raised again. Checked synchronously, before the linger's own teardown could run, so
    /// it does not depend on the output being Bluetooth.
    func testAPlayerThatRaisesStopsTheEngineSoTheNextClipStartsCold() throws {
        try XCTSkipIf(AudioOutputDevices.defaultOutputDeviceID() == 0,
                      "no output device: the raise only happens once the graph is running")
        final class Starts { var count = 0 }
        let starts = Starts()
        SpeechAudioPlayer.startEngineOverride = { engine in
            starts.count += 1
            try engine.start()
        }
        SpeechAudioPlayer.playNodeOverride = { _ in
            NSException(name: .internalInconsistencyException,
                        reason: "player did not see an IO cycle.").raise()
        }
        defer {
            SpeechAudioPlayer.startEngineOverride = nil
            SpeechAudioPlayer.playNodeOverride = nil
        }

        let player = SpeechAudioPlayer()
        defer { player.unload() }
        try player.load(data: try toneWAV(seconds: 0.4))

        player.play()
        XCTAssertEqual(starts.count, 1, "the first clip should start the engine")
        XCTAssertFalse(player.isEngineRunning, "a player that raised left the engine running, to be reused by the next clip")

        player.play()
        XCTAssertEqual(starts.count, 2, "the next clip reused the engine that was not rendering instead of starting it cold")
        XCTAssertFalse(player.isEngineRunning)
    }
}
