import AVFoundation
import XCTest
@testable import Baton

/// State-machine coverage for `StreamingPlaybackController` — queue navigation,
/// next-past-end, volume clamping, capture suspend/resume, and queue persistence.
/// No real streaming: an injected URL provider returns a throwaway file URL, and
/// the controller sets its transport state synchronously.
@MainActor
final class StreamingPlaybackControllerTests: XCTestCase {
    /// Isolated persistence store — a fresh XCTestCase instance is created per test
    /// method, so this lazily clears + provides a clean suite per test, and nothing
    /// ever touches the real app's `.standard` domain.
    private let suiteName = "io.tonebox.tests.streamingplayback"
    private lazy var suite: UserDefaults = {
        let store = UserDefaults(suiteName: suiteName)!
        store.removePersistentDomain(forName: suiteName)
        return store
    }()

    private func makeController() -> StreamingPlaybackController {
        StreamingPlaybackController(
            streamURLProvider: { _ in URL(string: "file:///dev/null")! },
            defaults: suite,
            systemNowPlaying: false
        )
    }

    private func song(_ id: String) -> NavidromeSong {
        NavidromeSong(id: id, title: "Song \(id)", artist: "Artist", album: nil, duration: nil, coverArtID: nil)
    }

    func testPlaySetsQueueAndNowPlaying() {
        let c = makeController()
        c.play([song("a"), song("b")])
        XCTAssertEqual(c.state, .playing)
        XCTAssertEqual(c.nowPlaying?.id, "a")
        XCTAssertEqual(c.queue.count, 2)
    }

    func testNextAdvancesAndStopsPastEnd() {
        let c = makeController()
        c.play([song("a"), song("b")])
        c.next()
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.state, .playing)
        c.next() // past the end
        XCTAssertEqual(c.state, .idle)
    }

    func testPreviousGoesBackWhenEarlyInTrack() {
        let c = makeController()
        c.play([song("a"), song("b"), song("c")], startAt: 1)
        XCTAssertEqual(c.nowPlaying?.id, "b")
        c.previous() // currentTime 0, index 1 → previous track
        XCTAssertEqual(c.nowPlaying?.id, "a")
    }

    func testPreviousAtStartRestartsCurrent() {
        let c = makeController()
        c.play([song("a"), song("b")])
        c.previous() // index 0 → restart, stay on a
        XCTAssertEqual(c.nowPlaying?.id, "a")
        XCTAssertEqual(c.currentIndex, 0)
    }

    func testEnqueueOnEmptyStartsPlayback() {
        let c = makeController()
        c.enqueue([song("x")])
        XCTAssertEqual(c.state, .playing)
        XCTAssertEqual(c.nowPlaying?.id, "x")
    }

    func testEnqueueWhilePlayingAppendsOnly() {
        let c = makeController()
        c.play([song("a")])
        c.enqueue([song("b")])
        XCTAssertEqual(c.queue.map(\.id), ["a", "b"])
        XCTAssertEqual(c.nowPlaying?.id, "a") // didn't jump
    }

    func testPlayNextInsertsAfterCurrentNotAtEnd() {
        let c = makeController()
        c.play([song("a"), song("b"), song("c")]) // current = a (index 0)
        c.playNext([song("x")])
        XCTAssertEqual(c.queue.map(\.id), ["a", "x", "b", "c"]) // right after current
        XCTAssertEqual(c.nowPlaying?.id, "a") // current unchanged
    }

    func testPlayNextOnEmptyQueueStartsPlayback() {
        let c = makeController()
        c.playNext([song("x")])
        XCTAssertEqual(c.state, .playing)
        XCTAssertEqual(c.nowPlaying?.id, "x")
    }

    func testClearQueueStopsAndEmpties() {
        let c = makeController()
        c.play([song("a"), song("b")])
        c.clearQueue()
        XCTAssertTrue(c.queue.isEmpty)
        XCTAssertNil(c.nowPlaying)
        XCTAssertEqual(c.state, .idle)
    }

    // MARK: - Queue source

    func testPlaySetsAndClearResetsQueueSource() {
        let c = makeController()
        let src = StreamingPlaybackController.QueueSource(label: "My Playlist", kind: .playlist, id: "pl1")
        c.play([song("a")], source: src)
        XCTAssertEqual(c.queueSource, src)
        c.clearQueue()
        XCTAssertNil(c.queueSource)
    }

    func testQueueSourcePersistsAndRestores() {
        let c1 = makeController()
        c1.play([song("a"), song("b")], source: .init(label: "Radio X", kind: .radio, id: nil))
        let c2 = makeController()
        c2.restoreQueue()
        XCTAssertEqual(c2.queueSource?.label, "Radio X")
        XCTAssertEqual(c2.queueSource?.kind, .radio)
    }

    // MARK: - Mute

    func testToggleMuteIsIndependentOfVolume() {
        let c = makeController()
        c.setVolume(percent: 60)
        c.toggleMute()
        XCTAssertTrue(c.isMuted)
        XCTAssertEqual(c.volumePercent, 60) // volume level preserved
        c.toggleMute()
        XCTAssertFalse(c.isMuted)
    }

    func testRaisingVolumeUnmutes() {
        let c = makeController()
        c.toggleMute()
        XCTAssertTrue(c.isMuted)
        c.setVolume(percent: 30)
        XCTAssertFalse(c.isMuted) // a positive volume unmutes
    }

    // MARK: - Gapless real-playback integration

    /// Synthesize a short mono sine-tone WAV to a temp file — a real, decodable asset the
    /// `AVQueuePlayer` can preload and auto-advance through, so the boundary is exercised by
    /// the real audio stack rather than a mock.
    private func makeToneFile(frequency: Double, seconds: Double, name: String) throws -> URL {
        let sampleRate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.floatChannelData![0]
        for i in 0 ..< Int(frames) {
            samples[i] = Float(sin(2.0 * .pi * frequency * Double(i) / sampleRate)) * 0.2
        }
        try file.write(from: buffer)
        return url
    }

    /// Real-hardware gapless pass: play two real tone files through the actual
    /// `AVQueuePlayer` and prove the track boundary was crossed by the **gapless**
    /// auto-advance (state reconciled onto the preloaded item) and **not** a reload — the
    /// exact behavior a mock-URL test can't reach. Plays audibly for ~2s.
    func testGaplessBoundaryUsesPreloadedItemNotReload() throws {
        let a = try makeToneFile(frequency: 440, seconds: 1.0, name: "gapless-a")
        let b = try makeToneFile(frequency: 660, seconds: 1.0, name: "gapless-b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let urls = ["a": a, "b": b]

        let c = StreamingPlaybackController(
            streamURLProvider: { urls[$0]! },
            defaults: suite,
            systemNowPlaying: false
        )
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b")])
        XCTAssertEqual(c.state, .playing)
        // Exactly one load for the first track; the second is preloaded, not loaded.
        XCTAssertEqual(c.loadCurrentCountForTesting, 1)

        // Let the first tone play out and the OS auto-advance to the preloaded second tone.
        let deadline = Date().addingTimeInterval(8)
        while c.currentIndex == 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertEqual(c.currentIndex, 1, "did not advance to the second track")
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.state, .playing, "playback stalled across the boundary")
        XCTAssertEqual(c.gaplessAdvanceCountForTesting, 1, "boundary was not a gapless advance")
        XCTAssertEqual(c.loadCurrentCountForTesting, 1, "boundary triggered a reload (gap), not gapless")
        c.stop()
    }

    /// Removing the preloaded track must not leave its audio queued under a new name.
    ///
    /// The preload used to be validated by queue *index* alone. Play [a, b, c] and index 1
    /// is preloaded as "b"; remove "b" and index 1 still exists, now holding "c" — the
    /// index still matched, so the stale item for "b" stayed inserted in the AVQueuePlayer.
    /// At the boundary the OS played b's audio while the app reconciled its state onto c:
    /// the player naming one track and sounding another, which this codebase has already
    /// shipped once on the Lock Screen.
    ///
    /// Real tone files and the real AVQueuePlayer, because the bug lives in the interaction
    /// between our bookkeeping and the OS queue — a mocked URL cannot reach it.
    func testRemovingThePreloadedTrackDoesNotPlayItUnderTheNextTracksName() throws {
        let a = try makeToneFile(frequency: 440, seconds: 1.0, name: "stale-a")
        let b = try makeToneFile(frequency: 660, seconds: 1.0, name: "stale-b")
        let cFile = try makeToneFile(frequency: 880, seconds: 1.0, name: "stale-c")
        defer { for u in [a, b, cFile] { try? FileManager.default.removeItem(at: u) } }
        let urls = ["a": a, "b": b, "c": cFile]

        let c = StreamingPlaybackController(
            streamURLProvider: { urls[$0]! },
            defaults: suite,
            systemNowPlaying: false
        )
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b"), song("c")])
        XCTAssertEqual(c.state, .playing)

        // "b" is now preloaded at index 1. Pull it out from under the preload.
        c.removeFromQueue(at: IndexSet(integer: 1))
        XCTAssertEqual(c.queue.map(\.id), ["a", "c"])

        // Let the first tone finish and the boundary happen however it happens.
        let deadline = Date().addingTimeInterval(8)
        while c.currentIndex == 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        XCTAssertEqual(c.currentIndex, 1, "did not advance past the first track")
        XCTAssertEqual(c.nowPlaying?.id, "c", "the removed track's slot should now be c")
        XCTAssertEqual(c.state, .playing, "playback stalled across the boundary")

        // This is the whole test, and the reason the assertions above are not enough: on the
        // buggy code `nowPlaying` was ALSO "c", the queue was ALSO [a, c], and the boundary
        // was ALSO a gapless advance. Every piece of our own bookkeeping agreed. What
        // differed was the audio — the stale item for "b" was still queued in the
        // AVQueuePlayer, so the OS sounded b while the app said c. Only the playing item's
        // asset can tell the two apart.
        // The app's index advances a beat before the player swaps assets, and under load that
        // beat stretches. Wait for the audio layer to leave "a" rather than asserting into the
        // gap — a premature read reports the *previous* track, which is neither the bug this
        // guards (sounding "b", the removed one) nor the correct outcome, so it fails for a
        // reason that has nothing to do with the code. Observed on 2026-08-28 in a full gate
        // running alongside another project's release build.
        //
        // This costs the test nothing: the loop is bounded, so a player that never swaps still
        // fails, and a player sounding "b" leaves this loop immediately and fails on the
        // assertions below exactly as it did before.
        let swapDeadline = Date().addingTimeInterval(5)
        while c.currentItemURLForTesting?.path == a.path, Date() < swapDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }

        // Compared by path: a preloaded item carries a `?prefetch=1` marker on its URL, so
        // the whole URL is not equal even when the file is right.
        let sounding = c.currentItemURLForTesting?.path
        XCTAssertEqual(sounding, cFile.path,
                       "the app says it is playing c; the player must actually be sounding c")
        XCTAssertNotEqual(sounding, b.path,
                          "still sounding the track that was removed from the queue")
        c.stop()
    }

    /// A queue restored on launch loads **paused**, so the initial preload is skipped.
    /// Pressing play (`resume`) must buffer the next track, or the first boundary after
    /// launch reloads (gap) instead of gapless-advancing. Regression guard for that path.
    func testResumeAfterRestorePreloadsForGapless() {
        // Seed a persisted queue, then restore it in a fresh (paused) controller.
        let seed = makeController()
        seed.play([song("a"), song("b")])

        let c = makeController()
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.restoreQueue()
        XCTAssertEqual(c.state, .paused)
        XCTAssertEqual(c.nowPlaying?.id, "a")

        c.resume()
        c.simulateTrackEndedForTesting() // end of "a" with the (now) preloaded "b" queued
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.gaplessAdvanceCountForTesting, 1, "resume did not preload → boundary was a reload")
    }

    /// With offline mode on, a non-downloaded track must NOT fall back to
    /// streaming — the previously-no-op toggle now actually suppresses the network.
    ///
    /// The toggle is flipped in a throwaway suite. In this app-hosted target `.standard` is the
    /// owner's real `io.tonebox.baton` domain, and this test once wrote and cleared it there.
    func testOfflineModeSuppressesStreaming() {
        let suite = ThrowawayDefaults.make("offline-mode")
        StreamingPlaybackController.offlineModeDefaults = suite
        defer { StreamingPlaybackController.offlineModeDefaults = BatonStorage.defaults }
        suite.set(true, forKey: StreamingPlaybackController.offlineModeKey)
        XCTAssertThrowsError(try StreamingPlaybackController.resolveStreamURL(songID: "https://cdn.example.com/ep.mp3"))
    }

    func testOnlineModePlaysPodcastEnclosure() throws {
        StreamingPlaybackController.offlineModeDefaults = ThrowawayDefaults.make("online-mode")
        defer { StreamingPlaybackController.offlineModeDefaults = BatonStorage.defaults }
        let u = try StreamingPlaybackController.resolveStreamURL(songID: "https://cdn.example.com/ep.mp3")
        XCTAssertEqual(u.absoluteString, "https://cdn.example.com/ep.mp3")
    }

    /// A media-key play while radio is on air must drive the radio, not resume
    /// the library player over the live stream (double audio).
    func testRemotePlayRoutesToRadioWhenOnAir() {
        let c = makeController()
        c.play([song("a")])
        c.pause()
        var radioPlayed = false
        c.radioIsOnAir = { true }
        c.radioRemote = .init(play: { radioPlayed = true }, pause: {}, toggle: {}, next: {}, previous: {})
        c.handleRemotePlay()
        XCTAssertTrue(radioPlayed, "play key should drive radio when on air")
        XCTAssertEqual(c.state, .paused, "library player must NOT resume over the radio")
    }

    /// With no radio on air, remote play resumes the library player as normal.
    func testRemotePlayResumesLibraryWhenNoRadio() {
        let c = makeController()
        c.play([song("a")]); c.pause()
        c.radioIsOnAir = { false }
        c.handleRemotePlay()
        XCTAssertEqual(c.state, .playing)
    }

    /// A stream-load failure retries the SAME track first (preserving place)
    /// instead of immediately skipping and cascade-skipping the queue on a brief outage.
    func testLoadFailureRetriesSameTrackBeforeSkipping() {
        let c = makeController()
        c.play([song("a"), song("b"), song("c")])
        XCTAssertEqual(c.nowPlaying?.id, "a")
        c.simulateLoadFailureForTesting()
        XCTAssertEqual(c.nowPlaying?.id, "a", "first failure must retry the same track, not skip")
        XCTAssertEqual(c.sameTrackRetriesForTesting, 1)
        c.stop()
    }

    func testStallTimeoutClampsAndPersists() {
        let c = makeController()
        XCTAssertEqual(c.stallTimeoutSeconds, StreamingPlaybackController.defaultStallTimeout)
        // Out-of-range values clamp to the allowed window (same guard as the Settings slider).
        c.stallTimeoutSeconds = 999
        XCTAssertEqual(c.stallTimeoutSeconds, StreamingPlaybackController.maxStallTimeout)
        c.stallTimeoutSeconds = 1
        XCTAssertEqual(c.stallTimeoutSeconds, StreamingPlaybackController.minStallTimeout)
        // A valid value persists and is restored by a fresh controller on the same store.
        c.stallTimeoutSeconds = 30
        XCTAssertEqual(makeController().stallTimeoutSeconds, 30, "stall timeout must persist across launches")
    }

    /// Removing a selection that spans items BEFORE and including the current
    /// track must land on the current track's true successor, not skip past it.
    func testRemoveSpanningCurrentLandsOnSuccessor() {
        let c = makeController()
        c.play([song("a"), song("b"), song("c"), song("d"), song("e")], startAt: 2) // current = c
        XCTAssertEqual(c.nowPlaying?.id, "c")
        c.removeFromQueue(at: IndexSet([0, 2])) // remove a (before) and c (current)
        XCTAssertEqual(c.queue.map(\.id), ["b", "d", "e"])
        XCTAssertEqual(c.nowPlaying?.id, "d", "should play c's successor d, not skip to e")
    }

    /// A queue is the one list where the same item legitimately appears twice.
    ///
    /// "Play Next" on something already queued does exactly that, and both `moveQueueItem`
    /// and `removeFromQueue` re-find the current track by `firstIndex(where: id ==)` — which
    /// returns the *first* copy. Playing the second copy and deleting an unrelated earlier
    /// row therefore re-anchored playback onto the first one: the highlight jumped backwards
    /// and the next track became wrong. Same defect the queue's `ForEach` had, one layer down.
    func testRemovingARowKeepsPositionWhenTheSameSongIsQueuedTwice() {
        let c = makeController()
        c.play([song("a"), song("dup"), song("b"), song("dup"), song("c")], startAt: 3)
        XCTAssertEqual(c.currentIndex, 3, "playing the SECOND copy of dup")

        c.removeFromQueue(at: IndexSet([0])) // drop "a", which is before the current track
        XCTAssertEqual(c.queue.map(\.id), ["dup", "b", "dup", "c"])
        XCTAssertEqual(c.currentIndex, 2,
                       "must stay on the second copy — index 0 is a different row that happens to share an id")
        XCTAssertEqual(c.nowPlaying?.id, "dup")
    }

    // MARK: - Deleted content leaves the queue

    /// Deleting a clipping unlinked its file and told the player nothing. On Darwin an open file
    /// outlives its directory entry, so the audio played on to the end of something that no
    /// longer existed, and the queue went on offering it until someone pressed play and got a
    /// failure instead of a track.
    func testDroppingThePlayingItemMovesToItsSuccessor() {
        let c = makeController()
        c.play([song("a"), song("gone"), song("b")], startAt: 1)
        XCTAssertEqual(c.nowPlaying?.id, "gone")

        c.dropFromQueue(ids: ["gone"])

        XCTAssertEqual(c.queue.map(\.id), ["a", "b"], "the deleted item must not still be listed")
        XCTAssertEqual(c.nowPlaying?.id, "b", "playback moves on rather than continuing a dead file")
    }

    /// The single-clipping case, which is the one that was reported: nothing else is queued, so
    /// there is nothing to move on to and it must stop rather than carry on.
    func testDroppingTheOnlyItemStops() {
        let c = makeController()
        c.play([song("gone")])
        XCTAssertEqual(c.nowPlaying?.id, "gone")

        c.dropFromQueue(ids: ["gone"])

        XCTAssertTrue(c.queue.isEmpty)
        XCTAssertNotEqual(c.state, .playing, "a deleted clipping must not keep playing")
    }

    /// Deleting something further down the queue must not disturb what is playing.
    func testDroppingAQueuedItemLeavesThePlayingOneAlone() {
        let c = makeController()
        c.play([song("a"), song("b"), song("gone")], startAt: 1)

        c.dropFromQueue(ids: ["gone"])

        XCTAssertEqual(c.queue.map(\.id), ["a", "b"])
        XCTAssertEqual(c.nowPlaying?.id, "b", "an unrelated deletion must not move playback")
    }

    /// Every copy goes. A queue can hold the same item twice, and leaving the second one would
    /// mean the deleted clipping still played, just later — which is the bug wearing a delay.
    func testDroppingRemovesEveryCopyOfTheDeletedItem() {
        let c = makeController()
        c.play([song("gone"), song("a"), song("gone")], startAt: 1)

        c.dropFromQueue(ids: ["gone"])

        XCTAssertEqual(c.queue.map(\.id), ["a"])
        XCTAssertEqual(c.nowPlaying?.id, "a")
    }

    /// An id that is not queued must do nothing at all — deleting a clipping you were not
    /// listening to should not disturb whatever is playing.
    func testDroppingSomethingNotQueuedChangesNothing() {
        let c = makeController()
        c.play([song("a"), song("b")], startAt: 1)

        c.dropFromQueue(ids: ["never-queued"])

        XCTAssertEqual(c.queue.map(\.id), ["a", "b"])
        XCTAssertEqual(c.nowPlaying?.id, "b")
    }

    func testReorderingKeepsPositionWhenTheSameSongIsQueuedTwice() {
        let c = makeController()
        c.play([song("dup"), song("a"), song("dup"), song("b")], startAt: 2)
        XCTAssertEqual(c.currentIndex, 2)

        // Move "b" to the front. Nothing about the current track changed, so it must ride
        // along to index 3 rather than snapping to the copy at the top.
        c.moveQueueItem(from: IndexSet([3]), to: 0)
        XCTAssertEqual(c.queue.map(\.id), ["b", "dup", "a", "dup"])
        XCTAssertEqual(c.currentIndex, 3, "the current row moved by one; it did not become the other copy")
    }

    /// Releasable gate so a test can hold an async related-fetch open, act, then let it finish.
    private final class TestGate: @unchecked Sendable {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false
        func wait() async { if opened { return }; await withCheckedContinuation { continuation = $0 } }
        func open() { opened = true; continuation?.resume(); continuation = nil }
    }

    /// A related-track fetch that completes AFTER the user cleared the queue must not
    /// append its stale result onto the now-empty queue.
    func testStaleAutoplayFetchDoesNotAppendToAClearedQueue() async {
        let c = makeController()
        let gate = TestGate()
        c.relatedProvider = { _ in await gate.wait(); return [self.song("x"), self.song("y")] }
        c.play([song("a"), song("b")])
        c.autoplayEnabled = true // setter triggers extendQueueIfNeeded → the gated fetch
        c.clearQueue()           // user clears while the fetch is pending
        gate.open()              // fetch now resolves
        for _ in 0 ..< 20 { await Task.yield() }
        XCTAssertTrue(c.queue.isEmpty, "a stale top-up must not repopulate a cleared queue")
    }

    /// The EQ tap must be attached to the gapless PRELOAD item (before it plays), not
    /// only the current item — otherwise the EQ silently switches off at the boundary.
    func testEQAttachesToGaplessPreloadItem() {
        let c = makeController()
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        var attachCount = 0
        c.configureAudioMix = { _ in attachCount += 1 }
        c.play([song("a"), song("b")])
        XCTAssertGreaterThanOrEqual(attachCount, 2, "EQ was not attached to the gapless preload item")
        c.stop()
    }

    /// When the next track is a network stream, the player prefetches it to disk and swaps
    /// the queued streaming item for the local file — so the boundary hands off from a local
    /// file (zero-gap) even on transcoded streams. Uses an injected downloader (no network).
    func testGaplessPrefetchSwapsStreamForLocalFile() throws {
        let local = try makeToneFile(frequency: 440, seconds: 0.5, name: "prefetch")
        defer { try? FileManager.default.removeItem(at: local) }
        let c = StreamingPlaybackController(
            streamURLProvider: { URL(string: "https://example.invalid/\($0)")! }, // non-file → stream
            defaults: suite,
            systemNowPlaying: false,
            gaplessPrefetchDownloader: { _, _ in local }
        )
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b")])

        let deadline = Date().addingTimeInterval(4)
        while c.gaplessLocalSwapCountForTesting == 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(c.gaplessLocalSwapCountForTesting, 1, "stream preload was not swapped to the local prefetch")
        c.stop()
    }

    /// With "prefetch on Wi-Fi only" on and a metered connection, the prefetch download must
    /// not run (playback still works via the live stream).
    func testGaplessPrefetchSkippedOnMeteredWhenWifiOnly() throws {
        let local = try makeToneFile(frequency: 440, seconds: 0.5, name: "metered")
        defer { try? FileManager.default.removeItem(at: local) }
        var downloaderCalled = false
        let c = StreamingPlaybackController(
            streamURLProvider: { URL(string: "https://example.invalid/\($0)")! },
            defaults: suite,
            systemNowPlaying: false,
            gaplessPrefetchDownloader: { _, _ in downloaderCalled = true; return local },
            networkIsMetered: { true }
        )
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.gaplessPrefetchWifiOnly = true
        c.play([song("a"), song("b")])

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertFalse(downloaderCalled, "prefetch ran on a metered connection despite Wi-Fi-only")
        XCTAssertEqual(c.gaplessLocalSwapCountForTesting, 0)
        c.stop()
    }

    /// Clearing the prefetch cache mid-playback empties it, leaves the queue intact, and
    /// doesn't strand playback (the queued preload is rebuilt from the stream).
    func testClearGaplessCacheEmptiesAndIsSafe() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clr-\(UUID().uuidString)")
        let cache = MusicGaplessCache(directory: dir)
        let local = try makeToneFile(frequency: 440, seconds: 0.5, name: "clear")
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: dir) }
        let c = StreamingPlaybackController(
            streamURLProvider: { URL(string: "https://example.invalid/\($0)")! },
            defaults: suite,
            systemNowPlaying: false,
            gaplessCache: cache,
            gaplessPrefetchDownloader: { _, songID in cache.store(tempFile: local, songID: songID) }
        )
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b")])

        let deadline = Date().addingTimeInterval(3)
        while c.gaplessCacheSizeBytes == 0, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertGreaterThan(c.gaplessCacheSizeBytes, 0, "prefetch did not populate the cache")

        c.clearGaplessCache()
        XCTAssertEqual(c.gaplessCacheSizeBytes, 0)
        XCTAssertEqual(c.nowPlaying?.id, "a")
        XCTAssertEqual(c.queue.count, 2)
        c.stop()
    }

    /// After a track (and thus the queue) plays to its end, the AVQueuePlayer drains its
    /// item. Pressing play again must **restart** it — not sit on an empty player. Regression
    /// for "play does not work" after a track finished.
    ///
    /// Split into two tests deliberately. The original asserted on `currentTime` advancing,
    /// which meant a real AVFoundation decode against a wall-clock deadline — so it failed
    /// the release gate twice in one day under build load, reporting 0.0 while the code was
    /// perfectly correct. Raising the timeout was a workaround, not a fix: the assertion was
    /// measuring how fast the machine scheduled audio, not whether resume() worked.
    ///
    /// The behaviour that actually regressed is "resume() did not reload the drained item",
    /// and that is observable with no timing at all.
    ///
    /// **It flaked anyway, and `state == .idle` was the reason** (2026-08-12, inside the
    /// full gate; passed on the next run over the same tree, and passes in isolation).
    /// `loadsBefore` was 1 and the counter was still 1 afterwards, so `.idle` had genuinely
    /// been reached and `resume()` simply did not take the reload branch.
    ///
    /// The two are not the same observation, and the controller says so itself. `state`
    /// becomes `.idle` inside `endOfQueue()`, synchronously in the end-of-track handler;
    /// the branch `resume()` takes is decided by `player.currentItem == nil`, which is
    /// AVQueuePlayer's own bookkeeping. `handleEnded` has the note, written for the gapless
    /// path and true for this one: *"the end notification can fire before `currentItem`
    /// flips"*. Waiting for the first and then reading the second, synchronously, is a race
    /// whose window only opens under full-gate load.
    ///
    /// `TrackBoundary.isAtEnd` cannot rescue it either, though `endOfQueue()` does set
    /// `currentTime = duration`: it requires `duration > 1`, and this tone is exactly 1.0 s
    /// (`TransportTransitionsTests` pins `isAtEnd(currentTime: 1, duration: 1)` as false).
    /// So the drained item is the *only* thing that can select the reload branch here —
    /// which is correct, because a drained player is the regression this test is named for.
    /// Lengthening the tone would make the precondition deterministic and quietly stop
    /// testing that path, so the tone stays and the wait gets fixed instead.
    ///
    /// So: wait for the state the branch actually consults, and require it to be *stable*
    /// rather than merely observed once. The assertion itself stays exact —
    /// `loadsBefore + 1` is the regression this guards, and widening it would guard nothing.
    func testResumeAfterTrackEndReloadsTheDrainedItem() throws {
        let a = try makeToneFile(frequency: 440, seconds: 1.0, name: "resume-reload")
        defer { try? FileManager.default.removeItem(at: a) }
        let c = StreamingPlaybackController(
            streamURLProvider: { _ in a }, defaults: suite, systemNowPlaying: false
        )
        c.play([song("a")]) // single track → ends and stops (repeat off)

        let end = Date().addingTimeInterval(8)
        while c.state == .playing, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(c.state, .idle, "track did not finish")

        // Now the part the old version assumed: the player has actually let go of the item.
        // Held across three consecutive turns, so a value sampled mid-transition cannot pass
        // for a settled one.
        var settled = 0
        let drained = Date().addingTimeInterval(4)
        while settled < 3, Date() < drained {
            let isDrained = c.currentItemURLForTesting == nil
                || TrackBoundary.isAtEnd(currentTime: c.currentTime, duration: c.duration)
            settled = isDrained ? settled + 1 : 0
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        // A precondition, phrased as one. If this fails the player is still holding an item
        // seconds after the controller called the track finished, which is a finding in its
        // own right — and it is emphatically not "resume() is broken", which is what this
        // test used to report when it lost the race.
        XCTAssertGreaterThanOrEqual(
            settled, 3,
            "the player never settled into a drained state, so the reload branch this test exists to check was never reachable — this is a precondition failure, not a resume() regression"
        )

        // The deterministic assertion: a drained player must be reloaded, not play()ed.
        let loadsBefore = c.loadCurrentCountForTesting
        c.resume()
        XCTAssertEqual(c.loadCurrentCountForTesting, loadsBefore + 1,
                       "resume() after the queue drained must reload the item, not call play() on an empty player")
        XCTAssertEqual(c.state, .playing)
        XCTAssertEqual(c.nowPlaying?.id, "a")
        c.stop()
    }

    /// The end-to-end counterpart: audio genuinely flows again after a resume.
    ///
    /// This one touches real AVFoundation scheduling, so it **skips** rather than fails when
    /// the machine cannot start playback in a generous window. A skip says "not verified
    /// here"; a failure would say "the code is broken", and under build load that claim was
    /// false. The deterministic test above is what guards the regression.
    func testResumeAfterTrackEndProducesAudio() throws {
        let a = try makeToneFile(frequency: 440, seconds: 1.0, name: "resume-audio")
        defer { try? FileManager.default.removeItem(at: a) }
        let c = StreamingPlaybackController(
            streamURLProvider: { _ in a }, defaults: suite, systemNowPlaying: false
        )
        c.play([song("a")])
        let end = Date().addingTimeInterval(8)
        while c.state == .playing, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        try XCTSkipUnless(c.state == .idle, "track did not finish in time — environment too slow to judge")

        c.resume()
        let deadline = Date().addingTimeInterval(10)
        while c.currentTime < 0.15, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        defer { c.stop() }
        try XCTSkipUnless(c.currentTime > 0.1,
                          "playback did not advance within 10s — the machine could not schedule audio, "
                          + "not evidence that resume() is broken (see testResumeAfterTrackEndReloadsTheDrainedItem)")
        XCTAssertEqual(c.state, .playing)
    }

    // MARK: - Sleep timer

    func testSleepAtEndOfTrackPausesInsteadOfAdvancing() {
        let c = makeController()
        c.play([song("a"), song("b")])
        c.sleepAtEndOfTrack()
        XCTAssertTrue(c.sleepTimerArmed)
        c.simulateTrackEndedForTesting()
        XCTAssertEqual(c.state, .paused)
        XCTAssertEqual(c.nowPlaying?.id, "a") // did not advance to b
        XCTAssertFalse(c.sleepTimerArmed) // disarmed after firing
    }

    /// Found while flipping the gapless default on (2026-09-09): `play()` already preloads
    /// the next track for a true-gapless handoff, and arming the sleep timer *after* that
    /// preload exists did not withdraw it. `handleEnded()` then reconciled onto the
    /// preloaded item and kept playing straight through the boundary the sleep timer was
    /// meant to stop at — silently, because the OS had already handed audio off to track
    /// "b" before `handleEnded()` ran. Explicit `gaplessEnabled = true` here so this stays
    /// pinned regardless of what the default is.
    func testSleepAtEndOfTrackPausesEvenWithAGaplessPreloadAlreadyQueued() {
        let c = makeController()
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b")])
        c.sleepAtEndOfTrack()
        XCTAssertTrue(c.sleepTimerArmed)
        c.simulateTrackEndedForTesting()
        XCTAssertEqual(c.state, .paused, "a gapless preload made from before the timer was armed advanced through it")
        XCTAssertEqual(c.nowPlaying?.id, "a")
        XCTAssertFalse(c.sleepTimerArmed)
    }

    // MARK: - Gapless

    /// With gapless enabled, a simulated track-end must still advance the queue. In the
    /// test harness there's no real AVQueuePlayer auto-advancing the audio (no preloaded
    /// item is "current"), so `handleEnded` falls back to `advanceAfterEnd` and behaves
    /// exactly like the hard-cut path — a regression guard on the gapless gate.
    func testGaplessEnabledStillAdvancesOnTrackEnd() {
        let c = makeController()
        c.gaplessEnabled = true
        c.crossfadeSeconds = 0
        c.play([song("a"), song("b")])
        XCTAssertEqual(c.nowPlaying?.id, "a")
        c.simulateTrackEndedForTesting()
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.state, .playing)
        c.simulateTrackEndedForTesting() // off the end → stop (repeat off)
        XCTAssertEqual(c.state, .idle)
    }

    /// Toggling gapless mid-queue must not disturb the queue, current track, or state.
    func testTogglingGaplessIsQueueSafe() {
        let c = makeController()
        c.play([song("a"), song("b"), song("c")], startAt: 1)
        c.gaplessEnabled = true
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.queue.count, 3)
        c.gaplessEnabled = false
        XCTAssertEqual(c.nowPlaying?.id, "b")
        XCTAssertEqual(c.queue.count, 3)
        XCTAssertEqual(c.state, .playing)
    }

    /// Owner decision, 2026-09-09: gapless defaults on. A fresh install (nothing ever
    /// written to `gaplessKey`) must come up with gapless already enabled, not off.
    func testGaplessEnabledDefaultsToTrueOnFreshInstall() {
        let c = makeController()
        XCTAssertTrue(c.gaplessEnabled)
    }

    /// The flip to "on by default" must not overwrite a choice someone already made. A
    /// stored `false` — not merely absent — has to survive a fresh controller reading the
    /// same suite, which is the whole point of reading `object(forKey:) == nil` rather than
    /// `bool(forKey:)` for the "never touched this" signal.
    func testGaplessEnabledRespectsStoredFalse() {
        suite.set(false, forKey: StreamingPlaybackController.gaplessKey)
        let c = makeController()
        XCTAssertFalse(c.gaplessEnabled)
    }

    func testCancelSleepTimerDisarms() {
        let c = makeController()
        c.play([song("a")])
        c.setSleepTimer(minutes: 30)
        XCTAssertTrue(c.sleepTimerArmed)
        c.cancelSleepTimer()
        XCTAssertFalse(c.sleepTimerArmed)
    }

    func testVolumeClamps() {
        let c = makeController()
        c.setVolume(percent: 150)
        XCTAssertEqual(c.volumePercent, 100)
        c.setVolume(percent: -5)
        XCTAssertEqual(c.volumePercent, 0)
        c.setVolume(percent: 42)
        XCTAssertEqual(c.volumePercent, 42)
    }

    // MARK: - Capture coordination

    func testSuspendAndResumeAroundCapture() {
        let c = makeController()
        c.play([song("a")])
        c.suspendForCapture()
        XCTAssertEqual(c.state, .paused)
        c.resumeAfterCapture()
        XCTAssertEqual(c.state, .playing)
    }

    func testResumeDoesNotOverrideManualStop() {
        let c = makeController()
        c.play([song("a")])
        c.suspendForCapture()
        c.stop() // user stops while suspended
        XCTAssertEqual(c.state, .idle)
        c.resumeAfterCapture()
        XCTAssertEqual(c.state, .idle) // stays stopped
    }

    func testSuspendNoOpWhenNotPlaying() {
        let c = makeController()
        c.suspendForCapture() // nothing playing
        c.resumeAfterCapture()
        XCTAssertEqual(c.state, .idle)
    }

    // MARK: - Audio focus (owner-token)

    func testAudioFocusSuspendReleaseRestoresPlayback() {
        let c = makeController()
        c.play([song("a")])
        let token = c.acquireAudioFocusSuspend(owner: "ducker")
        XCTAssertEqual(c.state, .paused)
        c.releaseAudioFocus(token) // nothing intervened → resume
        XCTAssertEqual(c.state, .playing)
    }

    func testAudioFocusManualPauseCancelsAutoResume() {
        let c = makeController()
        c.play([song("a")])
        let token = c.acquireAudioFocusSuspend(owner: "ducker")
        XCTAssertEqual(c.state, .paused)
        c.pause() // user manually pauses while ducked (state stays .paused)
        c.releaseAudioFocus(token) // must NOT auto-resume — user intervened
        XCTAssertEqual(c.state, .paused)
    }

    func testAudioFocusManualNextCancelsAutoResume() {
        let c = makeController()
        c.play([song("a"), song("b")])
        let token = c.acquireAudioFocusSuspend(owner: "ducker")
        c.next() // user changes track while ducked
        XCTAssertEqual(c.nowPlaying?.id, "b")
        c.releaseAudioFocus(token) // no-op: intervention bumped the generation
        // next() resumed playback on "b"; release must leave it untouched, not re-resume.
        XCTAssertEqual(c.nowPlaying?.id, "b")
    }

    func testAudioFocusStaleTokenIsNoOp() {
        let c = makeController()
        c.play([song("a")])
        let stale = c.acquireAudioFocusSuspend(owner: "first")
        // A second acquire supersedes the first (last-writer-wins).
        _ = c.acquireAudioFocusSuspend(owner: "second")
        c.pause() // ensure paused; releasing the stale token must not resume
        c.releaseAudioFocus(stale) // stale holder → no-op
        XCTAssertEqual(c.state, .paused)
    }

    /// A second duck over a first must restore the level from before the first
    /// The first token is superseded, so its release does nothing; the
    /// second used to record the already-ducked level, and the volume stayed ducked for good.
    func testAudioFocusDuckOverADuckRestoresTheLevelBeforeTheFirst() {
        let c = makeController()
        c.setVolume(percent: 70)
        c.play([song("a")])
        let first = c.acquireAudioFocusDuck(owner: "first", toPercent: 20)
        XCTAssertEqual(c.volumePercent, 20, "precondition: the first duck lowered the level")
        let second = c.acquireAudioFocusDuck(owner: "second", toPercent: 20)

        XCTAssertFalse(c.releaseAudioFocus(first), "the superseded holder releases as a no-op")
        c.releaseAudioFocus(second)

        XCTAssertEqual(c.volumePercent, 70, "the volume stayed ducked after both holders let go")
    }

    // MARK: - Persistence

    func testQueuePersistsAndRestoresPaused() {
        // c1 and c2 share the isolated suite, so c2 restores what c1 persisted.
        let c1 = makeController()
        c1.play([song("a"), song("b"), song("c")], startAt: 1)

        let c2 = makeController()
        c2.restoreQueue()
        XCTAssertEqual(c2.queue.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(c2.currentIndex, 1)
        XCTAssertEqual(c2.nowPlaying?.id, "b")
        XCTAssertEqual(c2.state, .paused) // restored paused, not playing
    }

    // MARK: - Repeat / shuffle

    func testOnTrackEndOffStopsAtEnd() {
        typealias P = StreamingPlaybackController
        XCTAssertEqual(P.onTrackEnd(current: 0, count: 3, repeatMode: .off), .play(1))
        XCTAssertEqual(P.onTrackEnd(current: 2, count: 3, repeatMode: .off), .stop)
    }

    func testOnTrackEndAllWrapsAndOneReplays() {
        typealias P = StreamingPlaybackController
        XCTAssertEqual(P.onTrackEnd(current: 2, count: 3, repeatMode: .all), .play(0))
        XCTAssertEqual(P.onTrackEnd(current: 1, count: 3, repeatMode: .one), .replay)
    }

    func testOnManualNextWrapsWhenRepeating() {
        typealias P = StreamingPlaybackController
        XCTAssertEqual(P.onManualNext(current: 2, count: 3, repeatMode: .off), .stop)
        XCTAssertEqual(P.onManualNext(current: 2, count: 3, repeatMode: .all), .play(0))
        XCTAssertEqual(P.onManualNext(current: 2, count: 3, repeatMode: .one), .play(0))
    }

    func testCycleRepeatOrder() {
        let c = makeController()
        XCTAssertEqual(c.repeatMode, .off)
        c.cycleRepeat(); XCTAssertEqual(c.repeatMode, .all)
        c.cycleRepeat(); XCTAssertEqual(c.repeatMode, .one)
        c.cycleRepeat(); XCTAssertEqual(c.repeatMode, .off)
    }

    func testRepeatAllWrapsOnManualNext() {
        let c = makeController()
        c.play([song("a"), song("b")])
        c.cycleRepeat() // .all
        c.next() // a → b
        c.next() // b → wrap to a
        XCTAssertEqual(c.nowPlaying?.id, "a")
    }

    func testShuffleKeepsCurrentFirstAndUnshuffleRestores() {
        let c = makeController()
        let original = ["a", "b", "c", "d", "e"]
        c.play(original.map(song), startAt: 2) // current = "c"
        c.toggleShuffle()
        XCTAssertTrue(c.isShuffled)
        XCTAssertEqual(c.nowPlaying?.id, "c") // current stays selected
        XCTAssertEqual(c.queue.first?.id, "c") // current moved to front
        XCTAssertEqual(Set(c.queue.map(\.id)), Set(original)) // no tracks lost
        c.toggleShuffle()
        XCTAssertFalse(c.isShuffled)
        XCTAssertEqual(c.queue.map(\.id), original) // original order restored
        XCTAssertEqual(c.nowPlaying?.id, "c")
    }
}
