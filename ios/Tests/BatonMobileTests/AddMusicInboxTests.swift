import BatonSubsonicModels
import XCTest
@testable import BatonMobile

/// What the share inbox may hand over while something already waits for its screen (Add Music,
/// An internal task review): a waiting Add Music never blocks a document, a waiting document never
/// blocks audio, and nothing waiting is overwritten.
@MainActor
final class AddMusicInboxTests: XCTestCase {
    func testNothingWaitingTakesAnything() {
        XCTAssertEqual(MobileDocuments.inboxClaim(documentsOn: true, documentPending: false, addMusicPending: false), .everything)
        XCTAssertEqual(MobileDocuments.inboxClaim(documentsOn: false, documentPending: false, addMusicPending: false), .audio,
                       "with documents off only audio is taken; a document waits for the switch")
    }

    func testAWaitingAddMusicDoesNotBlockADocument() {
        XCTAssertEqual(MobileDocuments.inboxClaim(documentsOn: true, documentPending: false, addMusicPending: true), .documents)
        XCTAssertNil(MobileDocuments.inboxClaim(documentsOn: false, documentPending: false, addMusicPending: true))
    }

    func testAWaitingDocumentDoesNotBlockAudio() {
        XCTAssertEqual(MobileDocuments.inboxClaim(documentsOn: true, documentPending: true, addMusicPending: false), .audio)
        XCTAssertNil(MobileDocuments.inboxClaim(documentsOn: true, documentPending: true, addMusicPending: true))
    }

    /// A second file opened while Add Music is up waits its turn instead of replacing the sheet,
    /// which would cancel the upload under way, then opens once it closes.
    func testAFileOpenedWhileAddMusicIsUpWaitsItsTurn() {
        let first = URL(fileURLWithPath: "/tmp/imports/one.mp3")
        let second = URL(fileURLWithPath: "/tmp/imports/two.mp3")
        var waiting: [URL] = []
        let current = AddMusicRequest.offer(first, to: nil, waiting: &waiting)
        XCTAssertEqual(current.file, first)
        XCTAssertEqual(AddMusicRequest.offer(second, to: current, waiting: &waiting), current,
                       "the sheet on screen keeps its request")
        XCTAssertEqual(waiting, [second])
        XCTAssertEqual(AddMusicRequest.next(after: &waiting)?.file, second, "then the waiting file has its turn")
        XCTAssertNil(AddMusicRequest.next(after: &waiting), "and with none left, Add Music closes")
    }

    /// A song shared to Baton while Add Music was up stayed in the inbox (`inboxClaim` left audio
    /// alone); closing the sheet opens it, after any file opened here.
    func testASongSharedWhileAddMusicIsUpOpensWhenItCloses() {
        let opened = URL(fileURLWithPath: "/tmp/imports/opened.mp3")
        let shared = URL(fileURLWithPath: "/tmp/imports/shared.flac")
        var inbox = [shared]
        var claims = 0
        let claim: () -> URL? = { claims += 1; return inbox.isEmpty ? nil : inbox.removeFirst() }
        var waiting = [opened]
        XCTAssertEqual(AddMusicRequest.next(after: &waiting, inbox: claim)?.file, opened, "a file opened here goes first")
        XCTAssertEqual(claims, 0, "and the inbox is not touched while one waits")
        XCTAssertEqual(AddMusicRequest.next(after: &waiting, inbox: claim)?.file, shared, "then the shared song")
        XCTAssertNil(AddMusicRequest.next(after: &waiting, inbox: claim), "and with both gone, Add Music closes")
    }

    /// The real inbox: only audio is taken when Add Music closes, and a document stays for its
    /// own screen.
    func testClosingAddMusicTakesOnlyAudioFromTheInbox() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("addmusic-inbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = PendingShareInbox(root: root)
        let song = root.deletingLastPathComponent().appendingPathComponent("song-\(UUID().uuidString).mp3")
        try Data("ID3".utf8).write(to: song)
        defer { try? FileManager.default.removeItem(at: song) }
        _ = try inbox.writeText("A page", originalName: "Notes.txt", now: Date().addingTimeInterval(-2))
        _ = try inbox.writeFile(copying: song, originalName: "Song.mp3", now: Date().addingTimeInterval(-1))
        let claimed = MobileDocuments.claimSharedImport(from: inbox, kinds: .audio)
        XCTAssertEqual(claimed?.pathExtension, "mp3", "the song, though the page is older")
        XCTAssertNil(MobileDocuments.claimSharedImport(from: inbox, kinds: .audio), "taken once")
        XCTAssertNotNil(MobileDocuments.claimSharedImport(from: inbox, kinds: .documents), "and the page is still there for its screen")
    }

    /// The extension's audio list is the formats Add Music takes, no more (no .caf, .amr, .m4r).
    func testTheShareExtensionsAudioListIsTheContractsFormats() {
        XCTAssertEqual(PendingShareInbox.audioExtensions, Set(LibraryImportContract.Format.allCases.map(\.rawValue)))
        for name in ["Voice memo.caf", "Ringtone.m4r", "Recording.amr"] {
            XCTAssertFalse(PendingShareInbox.isAudioName(name), name)
        }
    }
}
