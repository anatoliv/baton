import BatonSubsonicKit
import BatonSubsonicModels
import XCTest
@testable import BatonPlaybackKit

/// Handoff had no tests at all, which is how the Mac shipped the saving half without the
/// asking half (M-F7) and how the public demo, whose `demo` account is shared with the
/// whole internet, was a server like any other (M-F13).
@MainActor
final class QueueHandoffTests: XCTestCase {

    // MARK: - Doubles

    /// Records what handoff asked the server to do, and hands back a queue on request.
    private final class ServerSpy: @unchecked Sendable {
        var urlString = "https://music.example"
        var isConfigured = true
        var saved: NavidromePlayQueue?
        var fetches = 0
        var saves = 0
        var savedIndex: Int?
        var saveSucceeds = true
        var storedQueue: NavidromePlayQueue?

        @MainActor
        func server() -> QueueHandoff.Server {
            QueueHandoff.Server(
                urlString: { self.urlString },
                isConfigured: { self.isConfigured },
                fetchQueue: {
                    self.fetches += 1
                    return self.storedQueue
                },
                saveQueue: { ids, current, positionMs, index in
                    self.saves += 1
                    self.savedIndex = index
                    guard self.saveSucceeds else { return false }
                    self.saved = NavidromePlayQueue(
                        songs: ids.map { Self.song($0) }, currentID: current, positionMs: positionMs
                    )
                    return true
                }
            )
        }

        static func song(_ id: String) -> NavidromeSong {
            NavidromeSong(id: id, title: "Title \(id)", artist: "Artist", album: nil,
                          albumID: nil, duration: 200, coverArtID: nil)
        }
    }

    private func song(_ id: String) -> NavidromeSong { ServerSpy.song(id) }

    /// `saveNow` hands the write to a detached Task, so an assertion made in the same turn
    /// sees nothing whether the save was suppressed or merely not yet run. Waiting first is
    /// what makes "no save" a real observation instead of a race the test always wins.
    private func settle() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// A throwaway suite per handoff. Declining writes the answered digest, and a test that
    /// fell through to `BatonStorage.defaults` would write it into the owner's real domain.
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: ThrowawayDefaults.name("handoff.answered"))!
    }

    private func makeController() -> StreamingPlaybackController {
        StreamingPlaybackController(
            streamURLProvider: { URL(string: "file:///dev/null?id=\($0)")! },
            defaults: UserDefaults(suiteName: ThrowawayDefaults.name("handoff"))!,
            systemNowPlaying: false
        )
    }

    // MARK: - M-F7: the Mac has to be able to receive an offer

    func testAQueueSavedByAnotherClientBecomesAnOffer() async {
        let spy = ServerSpy()
        spy.storedQueue = NavidromePlayQueue(
            songs: [song("a"), song("b")], currentID: "b", positionMs: 42_000, changedBy: "baton-ios"
        )
        let handoff = QueueHandoff(controller: makeController(), server: spy.server(), defaults: makeDefaults())

        await handoff.checkForHandoff()

        XCTAssertNotNil(handoff.offer)
        XCTAssertEqual(handoff.offer?.currentTitle, "Title b")
    }

    func testOurOwnSnapshotIsNeverOfferedBack() async {
        let spy = ServerSpy()
        spy.storedQueue = NavidromePlayQueue(
            songs: [song("a")], currentID: "a", positionMs: 0, changedBy: QueueHandoff.ownClientName
        )
        let handoff = QueueHandoff(controller: makeController(), server: spy.server(), defaults: makeDefaults())

        await handoff.checkForHandoff()

        XCTAssertNil(handoff.offer)
    }

    // MARK: - M-F13: never the shared public demo

    /// The play-queue slot is per account, and on the demo the account is `demo`/`demo`,
    /// published on Navidrome's own site. Saving there publishes the queue to strangers.
    func testNothingIsSavedToThePublicDemo() async {
        let spy = ServerSpy()
        spy.urlString = NavidromePublicDemo.url
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("a"), song("b")])

        handoff.saveNow()
        await settle()

        XCTAssertEqual(spy.saves, 0)
        XCTAssertNil(spy.saved)
    }

    func testNoOfferIsFetchedFromThePublicDemo() async {
        let spy = ServerSpy()
        spy.urlString = NavidromePublicDemo.url
        spy.storedQueue = NavidromePlayQueue(songs: [song("a")], changedBy: "someone-else")
        let handoff = QueueHandoff(controller: makeController(), server: spy.server(), defaults: makeDefaults())

        await handoff.checkForHandoff()

        XCTAssertEqual(spy.fetches, 0, "the demo slot must not even be read")
        XCTAssertNil(handoff.offer)
    }

    /// Matched on host, so an edited scheme, port or path is still the demo — and an
    /// ordinary server is still ordinary.
    func testTheDemoIsRecognisedByHostAlone() {
        XCTAssertTrue(QueueHandoff.isSharedPublicServer("https://demo.navidrome.org"))
        XCTAssertTrue(QueueHandoff.isSharedPublicServer("http://demo.navidrome.org:4533/music"))
        XCTAssertTrue(QueueHandoff.isSharedPublicServer("https://DEMO.Navidrome.ORG"))
        XCTAssertFalse(QueueHandoff.isSharedPublicServer("https://music.example"))
        XCTAssertFalse(QueueHandoff.isSharedPublicServer("https://demo.navidrome.org.example.com"))
        XCTAssertFalse(QueueHandoff.isSharedPublicServer(""))
    }

    /// The gate is the demo, not handoff itself: an ordinary server still saves.
    func testAnOrdinaryServerStillSaves() async {
        let spy = ServerSpy()
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("a"), song("b")])

        handoff.saveNow()
        await settle()

        XCTAssertEqual(spy.saves, 1)
        XCTAssertEqual(spy.saved?.songs.map(\.id), ["a", "b"])
    }

    // MARK: - An answered offer stays answered

    private func phoneQueue(position: Int = 42_000, current: String = "b") -> NavidromePlayQueue {
        NavidromePlayQueue(songs: [song("a"), song("b")], currentID: current,
                           positionMs: position, changedBy: "baton-ios")
    }

    /// The reported nag: Not now, relaunch, the same queue offered again, every launch.
    func testADeclinedSnapshotIsNotOfferedAgainAtTheNextLaunch() async {
        let spy = ServerSpy()
        spy.storedQueue = phoneQueue()
        let defaults = makeDefaults()

        let first = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await first.checkForHandoff()
        XCTAssertNotNil(first.offer)
        first.declineOffer()

        // A fresh instance is a fresh launch; only the defaults carry over.
        let second = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await second.checkForHandoff()
        XCTAssertNil(second.offer, "the same snapshot, already declined, must not be offered again")
    }

    /// Declining one snapshot must not silence the next thing the other device saves.
    func testANewSaveAfterADeclineIsOfferedNormally() async {
        let spy = ServerSpy()
        spy.storedQueue = phoneQueue()
        let defaults = makeDefaults()

        let first = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await first.checkForHandoff()
        first.declineOffer()

        spy.storedQueue = phoneQueue(position: 95_000)
        let second = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await second.checkForHandoff()
        XCTAssertNotNil(second.offer, "a save that moved the playhead is a new offer")

        spy.storedQueue = phoneQueue(position: 95_000, current: "a")
        let third = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await third.checkForHandoff()
        XCTAssertNotNil(third.offer, "a save on a different song is a new offer")
    }

    /// Continue counts as an answer: if this device quits before it next pauses, the slot
    /// still holds the adopted snapshot, and offering the queue already playing is absurd.
    func testAnAcceptedSnapshotIsNotOfferedBack() async {
        let spy = ServerSpy()
        spy.storedQueue = phoneQueue()
        let defaults = makeDefaults()

        let first = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await first.checkForHandoff()
        first.acceptOffer()
        XCTAssertNil(first.offer)

        let second = QueueHandoff(controller: makeController(), server: spy.server(), defaults: defaults)
        await second.checkForHandoff()
        XCTAssertNil(second.offer)
    }

    /// Answers are per device. Another device's defaults (a different suite) still get offered.
    func testAnAnswerOnOneDeviceDoesNotSilenceAnother() async {
        let spy = ServerSpy()
        spy.storedQueue = phoneQueue()

        let here = QueueHandoff(controller: makeController(), server: spy.server(), defaults: makeDefaults())
        await here.checkForHandoff()
        here.declineOffer()

        let elsewhere = QueueHandoff(controller: makeController(), server: spy.server(), defaults: makeDefaults())
        await elsewhere.checkForHandoff()
        XCTAssertNotNil(elsewhere.offer)
    }

    /// Accepting keeps this device's shuffle setting and the sender's order: Play
    /// now turns shuffle off for a fresh start, and a handoff is not one.
    func testAcceptingAHandoffKeepsShuffleModeAndOrder() async {
        let spy = ServerSpy()
        spy.storedQueue = phoneQueue()
        let controller = makeController()
        if !controller.isShuffled { controller.toggleShuffle() }
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        await handoff.checkForHandoff()
        handoff.acceptOffer()
        XCTAssertTrue(controller.isShuffled)
        XCTAssertEqual(controller.queue.map(\.id), ["a", "b"])
        XCTAssertEqual(controller.nowPlaying?.id, "b")
        controller.toggleShuffle()
    }

    // MARK: - C2-20

    /// A reorder of the same songs, at the same track and place, was taken for "unchanged".
    func testAReorderIsSaved() async {
        let spy = ServerSpy()
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("a"), song("b"), song("c")])
        XCTAssertEqual(handoff.saveNow(), .sent)
        await settle()
        controller.moveQueueItem(from: IndexSet(integer: 2), to: 1)
        XCTAssertEqual(controller.queue.map(\.id), ["a", "c", "b"], "precondition: reordered")

        XCTAssertEqual(handoff.saveNow(), .sent, "the reorder was taken for an unchanged queue")
        await settle()
        XCTAssertEqual(spy.saved?.songs.map(\.id), ["a", "c", "b"])
    }

    /// A track kept on this device only (Add Music) is a `file://` id carrying a
    /// local path; the music server's play queue must never see one.
    func testDeviceOnlyTracksAreLeftOutOfTheSavedQueue() async {
        let spy = ServerSpy()
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        let local = song("file:///var/mobile/Containers/Data/Application/X/AddedMusic/t.mp3")
        controller.play([song("a"), local, song("b")], startAt: 2)

        XCTAssertEqual(handoff.saveNow(), .sent)
        await settle()
        XCTAssertEqual(spy.saved?.songs.map(\.id), ["a", "b"])
        XCTAssertEqual(spy.saved?.currentID, "b")
        XCTAssertEqual(spy.savedIndex, 1, "the index is the current song's place in what was saved")
    }

    func testAQueueOfOnlyDeviceOnlyTracksIsNotSaved() async {
        let spy = ServerSpy()
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("file:///tmp/AddedMusic/a.mp3")])
        XCTAssertEqual(handoff.saveNow(), .emptyQueue)
        await settle()
        XCTAssertEqual(spy.saves, 0)
    }

    /// A save that failed left its signature behind, so the same queue was "unchanged" from
    /// then on and never reached the server.
    func testAFailedSaveIsTriedAgain() async {
        let spy = ServerSpy()
        spy.saveSucceeds = false
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("a"), song("b")])
        handoff.saveNow()
        await settle()
        spy.saveSucceeds = true

        XCTAssertEqual(handoff.saveNow(), .sent, "a failed save made the retry read as unchanged")
        await settle()
        XCTAssertEqual(spy.saves, 2)
        XCTAssertEqual(spy.saved?.songs.map(\.id), ["a", "b"])
    }

    /// The current index goes with the save, so a song queued twice keeps the copy playing.
    func testTheCurrentIndexIsSent() async {
        let spy = ServerSpy()
        let controller = makeController()
        let handoff = QueueHandoff(controller: controller, server: spy.server(), defaults: makeDefaults())
        controller.play([song("a"), song("b"), song("a")], startAt: 2)
        handoff.saveNow()
        await settle()
        XCTAssertEqual(spy.savedIndex, 2)
    }
}
