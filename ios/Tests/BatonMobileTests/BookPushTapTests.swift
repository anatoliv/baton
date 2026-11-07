import XCTest
import BatonSubsonicKit
@testable import BatonMobile

/// Tapping "Chapter 1 is ready". The owner's TestFlight 1.5.12 phone opened on
/// the import screen of a book that had already been made, because the tap only noted the push.
/// The tap now closes an import screen whose book is with the Baton server, leaves one the person
/// has not sent, and takes them to Books, at the book when the phone knows it.
@MainActor
final class BookPushTapTests: XCTestCase {
    private let device = "6F1C2B9A-0D3E-4F5A-8B7C-1D2E3F4A5B6C"
    private let job = "job-the-pushed-book"
    private let otherJob = "job-another-book"
    private var reference: String { BookPushRegistration.reference(deviceID: device, jobID: job) }

    private func decide(books: [(jobID: String, documentID: String)] = [], shelf: Set<String> = [],
                        _ importScreen: BookPushTap.ImportScreen) -> BookPushTap {
        BookPushTap.decide(reference: reference, deviceID: device, books: books, shelf: shelf, importScreen: importScreen)
    }

    // MARK: The import screen

    func testTheImportScreenOfThePushedBookCloses() {
        XCTAssertTrue(decide(.sent(jobID: job, answered: true)).closesImport)
        XCTAssertTrue(decide(.sent(jobID: job, answered: false)).closesImport,
                      "the server is making chapter 1, so it has the book even if its answer never reached the phone")
    }

    func testAnImportScreenWhoseBookTheServerHasClosesWhicheverBookIsPushed() {
        XCTAssertTrue(decide(.sent(jobID: otherJob, answered: true)).closesImport)
    }

    func testAnImportScreenNotYetSentIsLeftAlone() {
        XCTAssertFalse(decide(.unsent).closesImport, "Make Audiobook was never pressed: the choices on it are unsaved")
        XCTAssertFalse(decide(.sent(jobID: otherJob, answered: false)).closesImport,
                       "another book still on its way: whether the server has it is not known")
        XCTAssertFalse(decide(.none).closesImport)
    }

    // MARK: Which book

    func testThePushedBookOpensWhenItIsOnTheShelf() {
        let books = [(jobID: otherJob, documentID: "doc-other"), (jobID: job, documentID: "doc-pushed")]
        XCTAssertEqual(decide(books: books, shelf: ["doc-other", "doc-pushed"], .none).documentID, "doc-pushed")
    }

    func testTheListOfBooksOpensWhenTheBookCannotBeShown() {
        let books = [(jobID: job, documentID: "doc-pushed")]
        XCTAssertNil(decide(books: books, shelf: [], .none).documentID, "not on the shelf yet: Books would say it is gone")
        XCTAssertNil(decide(books: [(jobID: otherJob, documentID: "doc-other")], shelf: ["doc-other"], .none).documentID,
                     "a push for a book this phone does not know")
        XCTAssertNil(BookPushTap.decide(reference: reference, deviceID: "another-install", books: books,
                                        shelf: ["doc-pushed"], importScreen: .none).documentID,
                     "the reference ties a push to a book for this install only")
    }

    // MARK: The model

    private var storedDocumentsSwitch: Any?
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("baton-book-push-tap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        storedDocumentsSwitch = BatonStorage.defaults.object(forKey: MobileDocuments.enabledKey)
        BatonStorage.defaults.removeObject(forKey: MobileDocuments.enabledKey)
        PendingImportStore.shared.clear()
    }

    override func tearDownWithError() throws {
        PendingImportStore.shared.clear()
        if let storedDocumentsSwitch {
            BatonStorage.defaults.set(storedDocumentsSwitch, forKey: MobileDocuments.enabledKey)
        }
        try? FileManager.default.removeItem(at: work)
    }

    private func offeredDocument(_ model: MobileModel) throws -> URL {
        let file = work.appendingPathComponent("Two Rooms.txt")
        try "Two Rooms\n\nChapter 1\n\nA small room.".write(to: file, atomically: true, encoding: .utf8)
        model.offerImport(file)
        return try XCTUnwrap(model.pendingDocumentImport)
    }

    func testTappingThePushClosesTheSentImportScreenAndShowsBooks() throws {
        let model = MobileModel()
        _ = try offeredDocument(model)
        let screen = model.importGeneration
        model.importSending(generation: screen, jobID: job)
        XCTAssertEqual(model.importScreenForPush, .sent(jobID: job, answered: false))
        model.importSent(generation: screen)
        XCTAssertEqual(model.importScreenForPush, .sent(jobID: job, answered: true))
        XCTAssertNil(PendingImportStore(directory: PendingImportStore.shared.directory).restore(),
                     "a sent book's document is not offered again after a relaunch")

        model.openBookPush(reference: BookPushRegistration.reference(deviceID: BookPushRegistration.shared.deviceID, jobID: job))
        XCTAssertNil(model.pendingDocumentImport, "the import screen closes")
        XCTAssertNotNil(model.booksReveal, "and Books is shown")
    }

    func testTappingThePushLeavesAnUnsentImportScreenUp() throws {
        let model = MobileModel()
        let pending = try offeredDocument(model)
        XCTAssertEqual(model.importScreenForPush, .unsent)
        model.openBookPush(reference: reference)
        XCTAssertEqual(model.pendingDocumentImport, pending, "nothing the person has not sent is thrown away")
        XCTAssertNotNil(model.booksReveal, "Books is behind it for when they close it")
        XCTAssertNotNil(PendingImportStore(directory: PendingImportStore.shared.directory).restore(), "and it is still kept")
        model.pendingDocumentImport = nil
    }

    func testAnEarlierScreensSendDoesNotCountForTheNextDocument() throws {
        let model = MobileModel()
        _ = try offeredDocument(model)
        let first = model.importGeneration
        model.importSending(generation: first, jobID: job)
        model.endImport(generation: first)   // Cancel while the upload is out
        let second = work.appendingPathComponent("A Second Door.txt")
        try "A Second Door\n\nChapter 1\n\nAnother room.".write(to: second, atomically: true, encoding: .utf8)
        model.offerImport(second)
        model.importSent(generation: first)  // the first upload answers late
        XCTAssertEqual(model.importScreenForPush, .unsent)
        model.openBookPush(reference: BookPushRegistration.reference(deviceID: BookPushRegistration.shared.deviceID, jobID: job))
        XCTAssertNotNil(model.pendingDocumentImport, "the second document's screen stays")
        model.pendingDocumentImport = nil
    }
}
