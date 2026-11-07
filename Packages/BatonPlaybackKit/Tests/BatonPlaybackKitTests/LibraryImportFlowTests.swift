import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import XCTest
@testable import BatonPlaybackKit

/// Add music in the apps (`specs/add-music.md`): inspecting a file, fetching a
/// link, keeping a track on the device, and the library path against a fake Baton server and a
/// fake music server.
@MainActor
final class LibraryImportFlowTests: XCTestCase {
    private var folder: URL!
    private var store: AddedMusicStore!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("add-music-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = AddedMusicStore(directory: folder.appendingPathComponent("store", isDirectory: true), excludesAudioFromBackup: false)
    }

    override func tearDown() async throws {
        LibraryImportDownload.testProtocolClasses = []
        StubProtocol.reset()
        try? FileManager.default.removeItem(at: folder)
    }

    /// The real 68 s MP3 the engine tests stream, under a name that carries an artist.
    private func fixture(named name: String = "Kimiko Ishizaka - Variatio 4.mp3") throws -> URL {
        let source = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/stream-fixture.mp3", withExtension: nil))
        let copy = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    private func flow(server: FakeServer? = nil, library: FakeLibrary? = nil) -> LibraryImportFlow {
        LibraryImportFlow(store: store, server: { server }, library: { library },
                          timing: .init(pollInterval: .milliseconds(5), scanTimeout: .seconds(2), findAttempts: 3))
    }

    // MARK: - Inspecting

    func testARealMP3IsInspectedAndNamedFromItsFileName() async throws {
        let url = try fixture()
        let candidate = try await LibraryImportInspector.inspect(url, originalName: url.lastPathComponent, limit: 100_000_000)
        XCTAssertEqual(candidate.format, .mp3)
        XCTAssertGreaterThan(candidate.durationSeconds ?? 0, 30)
        XCTAssertEqual(candidate.sha256, try GatewayFiles.sha256(of: url))
        XCTAssertTrue(candidate.playsOnThisDevice)
        let suggested = candidate.suggested
        XCTAssertEqual(suggested.title, candidate.tagTitle ?? "Variatio 4")
        XCTAssertEqual(suggested.artist, candidate.tagArtist ?? "Kimiko Ishizaka")
    }

    func testNotAudioAndUndecodableAndTooLargeAreRefusedInWords() async throws {
        let page = folder.appendingPathComponent("page.mp3")
        try Data("<!DOCTYPE html><html></html>".utf8).write(to: page)
        do { _ = try await LibraryImportInspector.inspect(page, originalName: "page.mp3", limit: 1_000_000); XCTFail("accepted a page") }
        catch { XCTAssertEqual(error as? LibraryImportProblem, .notAudio) }

        let broken = folder.appendingPathComponent("broken.mp3")
        try (Data("ID3".utf8) + Data(repeating: 0, count: 64)).write(to: broken)
        do { _ = try await LibraryImportInspector.inspect(broken, originalName: "broken.mp3", limit: 1_000_000); XCTFail("accepted junk") }
        catch { XCTAssertEqual(error as? LibraryImportProblem, .cannotDecode) }

        let url = try fixture()
        do { _ = try await LibraryImportInspector.inspect(url, originalName: "x.mp3", limit: 1024); XCTFail("accepted an oversize file") }
        catch { XCTAssertEqual(error as? LibraryImportProblem, .tooLarge(1024)) }
    }

    // MARK: - Keep on this device

    func testAFileKeptOnTheDevicePlaysAsALocalOnlyTrack() async throws {
        let flow = flow()
        await flow.refreshServer()
        XCTAssertEqual(flow.server.reason, LibraryImportProblem.noServer.errorDescription)
        await flow.open(file: try fixture())
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(flow.destination, .device, "with no Baton server the device is the default")
        flow.title = "Variation Four"
        flow.album = "Goldberg Variations"
        XCTAssertTrue(flow.canStart)
        await flow.start()
        guard case let .done(.onDevice(item)) = flow.step else { return XCTFail("not kept: \(flow.step)") }
        XCTAssertEqual(item.track.title, "Variation Four")
        XCTAssertTrue(item.isPresent)
        let song = item.asSong
        XCTAssertTrue(song.isLocalOnly, "a device-only track is never a server track")
        XCTAssertTrue(song.id.hasPrefix("file://"))
        XCTAssertFalse(ScrobbleService.isScrobblableForTesting(song), "device-only tracks are not scrobbled")
        XCTAssertEqual(song.album, "Goldberg Variations")

        // A fresh store over the same folder reads it back.
        let reopened = AddedMusicStore(directory: folder.appendingPathComponent("store", isDirectory: true), excludesAudioFromBackup: false)
        reopened.loadIfNeeded()
        XCTAssertEqual(reopened.items.map(\.track.title), ["Variation Four"])
    }

    func testTheSameBytesCannotBeKeptTwice() async throws {
        let first = flow()
        await first.open(file: try fixture())
        await first.start()
        let second = flow()
        await second.open(file: try fixture(named: "renamed copy.mp3"))
        XCTAssertNotNil(second.deviceUnavailableReason)
        XCTAssertFalse(second.canStart)
        XCTAssertEqual(store.items.count, 1)
        store.remove(id: store.items[0].id)
        XCTAssertEqual(store.items.count, 0)
    }

    // MARK: - Add to my library

    func testOffOnTheServerSaysWhyAndLeavesTheDevice() async throws {
        let server = FakeServer(status: .init(enabled: false, writable: false, folder: nil, maximumBytes: 0,
                                              reason: "Adding music is off on this Baton server."))
        let flow = flow(server: server, library: FakeLibrary())
        await flow.refreshServer()
        XCTAssertEqual(flow.server, .unavailable("Adding music is off on this Baton server."))
        await flow.open(file: try fixture())
        XCTAssertEqual(flow.destination, .device)
        flow.destination = .library
        XCTAssertFalse(flow.canStart)
    }

    /// Review finding 1: the library is offered only when the Baton server writes into the music
    /// server this app plays from.
    func testABatonServerOnAnotherMusicServerIsNotOffered() async throws {
        let library = FakeLibrary()
        library.origin = "http://192.168.1.20:4533"
        let flow = flow(server: FakeServer(), library: library)
        await flow.refreshServer()
        XCTAssertEqual(flow.server.reason, "Your Baton server adds music to a different music server than the one you're using.")
        await flow.open(file: try fixture())
        XCTAssertEqual(flow.destination, .device)
        flow.destination = .library
        XCTAssertFalse(flow.canStart)
    }

    func testWithNoMusicServerTheLibraryIsNotOffered() async throws {
        let flow = flow(server: FakeServer(), library: nil)
        await flow.refreshServer()
        XCTAssertEqual(flow.server.reason, LibraryImportProblem.noMusicServer.errorDescription)
    }

    /// Review finding 2: a same-title, same-artist song already in the library, of another
    /// length, is not the new track.
    func testAnExistingNamesakeOfAnotherLengthIsNotTakenForTheNewTrack() async throws {
        let library = FakeLibrary()
        library.songs = [NavidromeSong(id: "old", title: "Variatio 4", artist: "Kimiko Ishizaka", album: "Goldberg Variations",
                                       duration: 240, coverArtID: nil)]
        let flow = flow(server: FakeServer(), library: library)
        await flow.refreshServer()
        await flow.open(file: try fixture())
        flow.title = "Variatio 4"
        flow.artist = "Kimiko Ishizaka"
        flow.album = "Goldberg Variations"
        await flow.start()
        guard case .done(.savedNotListed) = flow.step else { return XCTFail("matched the old song: \(flow.step)") }
    }

    /// The same title, artist and length, listed before the upload, is still not the new track.
    func testASongListedBeforeTheUploadIsNeverTheNewTrack() async throws {
        let library = FakeLibrary()
        let flow = flow(server: FakeServer(), library: library)
        await flow.refreshServer()
        await flow.open(file: try fixture())
        flow.title = "Variatio 4"
        flow.artist = "Kimiko Ishizaka"
        let seconds = Int(try XCTUnwrap(flow.candidate?.durationSeconds).rounded())
        library.songs = [NavidromeSong(id: "old", title: "Variatio 4", artist: "Kimiko Ishizaka", album: nil, duration: seconds, coverArtID: nil)]
        await flow.start()
        guard case .done(.savedNotListed) = flow.step else { return XCTFail("matched the old song: \(flow.step)") }
    }

    /// Review finding 5: closing the sheet mid-upload stops the work; nothing scans or searches.
    func testACancelledAddGoesNoFurther() async throws {
        let server = FakeServer()
        server.uploadGate = { try? await Task.sleep(for: .seconds(5)) }
        let library = FakeLibrary()
        let flow = flow(server: server, library: library)
        await flow.refreshServer()
        await flow.open(file: try fixture())
        let work = Task { await flow.start() }
        try await Task.sleep(for: .milliseconds(200))
        let searchesBeforeCancel = library.searches
        work.cancel()
        await work.value
        XCTAssertEqual(library.scanPolls, 0, "no scan is waited on after the cancel")
        XCTAssertEqual(library.searches, searchesBeforeCancel, "no search after the cancel")
        if case .done = flow.step { XCTFail("a cancelled add must not finish: \(flow.step)") }
    }

    func testAnOlderServerIsToldApart() async throws {
        let server = FakeServer(status: nil)
        let flow = flow(server: server, library: FakeLibrary())
        await flow.refreshServer()
        XCTAssertEqual(flow.server.reason, LibraryImportProblem.serverTooOld.errorDescription)
    }

    func testUploadScanAndFind() async throws {
        let server = FakeServer()
        let library = FakeLibrary()
        library.scans = [true, true, false]
        let flow = flow(server: server, library: library)
        await flow.refreshServer()
        await flow.open(file: try fixture())
        XCTAssertEqual(flow.destination, .library, "with importing on, the library is the default")
        flow.title = "Variatio 4"
        flow.artist = "Kimiko Ishizaka"
        flow.album = "Goldberg Variations"
        flow.track = 5
        XCTAssertEqual(flow.plannedLibraryPath, "Baton Uploads/Kimiko Ishizaka/Goldberg Variations/05 Variatio 4.mp3")
        let duration = try XCTUnwrap(flow.candidate?.durationSeconds)
        library.songs = [
            NavidromeSong(id: "namesake", title: "Variatio 4", artist: "Someone Else", album: "Other", duration: 300, coverArtID: nil),
        ]
        // Listed by the music server only once the file has been sent.
        server.uploadGate = {
            library.songs.append(NavidromeSong(id: "nd-123", title: "Variatio 4", artist: "Kimiko Ishizaka",
                                               album: "Goldberg Variations", duration: Int(duration.rounded()), coverArtID: nil))
        }
        await flow.start()
        guard case let .done(.inLibrary(song, path)) = flow.step else { return XCTFail("not found: \(flow.step)") }
        XCTAssertEqual(song.id, "nd-123")
        XCTAssertEqual(path, "Baton Uploads/Kimiko Ishizaka/Goldberg Variations/05 Variatio 4.mp3")
        XCTAssertEqual(server.uploads.count, 1)
        XCTAssertEqual(server.uploads.first?.title, "Variatio 4")
        XCTAssertEqual(server.uploads.first?.track, 5)
        XCTAssertGreaterThanOrEqual(library.scanPolls, 3, "the flow waits for the scan to finish")
        XCTAssertEqual(store.items.count, 0, "nothing is kept on the device")
    }

    func testAFileTheServerAlreadyHasIsNotSentAgain() async throws {
        let server = FakeServer()
        let library = FakeLibrary()
        let flow = flow(server: server, library: library)
        await flow.refreshServer()
        await flow.open(file: try fixture())
        server.known[try XCTUnwrap(flow.candidate?.sha256)] = "Baton Uploads/Kimiko Ishizaka/Unknown Album/Variatio 4.mp3"
        library.songs = [NavidromeSong(id: "nd-1", title: flow.title, artist: flow.artist, album: nil, duration: nil, coverArtID: nil)]
        await flow.start()
        guard case .done(.inLibrary) = flow.step else { return XCTFail("\(flow.step)") }
        XCTAssertEqual(server.uploads.count, 0)
        XCTAssertEqual(library.scanPolls, 0, "a known file needs no scan")
    }

    func testNotFoundAfterTheScanSaysSoAndCarriesTheScanRefusal() async throws {
        let server = FakeServer()
        server.scanError = "The music server refused to scan: User not authorized."
        let flow = flow(server: server, library: FakeLibrary())
        await flow.refreshServer()
        await flow.open(file: try fixture())
        await flow.start()
        guard case let .done(.savedNotListed(_, message)) = flow.step else { return XCTFail("\(flow.step)") }
        XCTAssertTrue(message.contains("refused to scan"), message)
        XCTAssertTrue(message.hasPrefix("Saved to your music folder"), message)
    }

    func testAFolderTheServerCannotWriteIsAPlainFailure() async throws {
        let server = FakeServer()
        server.uploadError = .notWritable("Your Baton server can't write to its import folder (/music/Baton Uploads).")
        let flow = flow(server: server, library: FakeLibrary())
        await flow.refreshServer()
        await flow.open(file: try fixture())
        await flow.start()
        XCTAssertEqual(flow.step, .failed("Your Baton server can't write to its import folder (/music/Baton Uploads)."))
        flow.backToReview()
        XCTAssertEqual(flow.step, .review, "the file stays in hand to keep on the device instead")
    }

    // MARK: - Links

    func testAWebPageLinkIsRefused() async throws {
        LibraryImportDownload.testProtocolClasses = [StubProtocol.self]
        StubProtocol.set(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data("<html>video</html>".utf8))
        let flow = flow()
        await flow.open(link: "https://www.youtube.com/watch?v=abc")
        XCTAssertEqual(flow.step, .failed(LibraryImportProblem.webPage.errorDescription!))
    }

    /// Review finding 8: http is refused in words before any request is made.
    func testAPlainHTTPLinkIsRefusedInWords() async throws {
        LibraryImportDownload.testProtocolClasses = [StubProtocol.self]
        StubProtocol.set(status: 200, headers: ["Content-Type": "audio/mpeg"], body: try Data(contentsOf: try fixture()))
        let flow = flow()
        await flow.open(link: "http://files.example/track.mp3")
        XCTAssertEqual(flow.step, .failed(LibraryImportProblem.insecureLink.errorDescription!))
    }

    func testANonLinkAndAnOversizeLinkAreRefused() async throws {
        let flow = flow()
        await flow.open(link: "ftp://example.com/a.mp3")
        XCTAssertEqual(flow.step, .failed(LibraryImportProblem.notALink.errorDescription!))

        LibraryImportDownload.testProtocolClasses = [StubProtocol.self]
        StubProtocol.set(status: 200, headers: ["Content-Type": "audio/mpeg", "Content-Length": "999999999"],
                         body: Data(repeating: 0xFF, count: 16))
        await flow.open(link: "https://files.example/big.mp3")
        XCTAssertEqual(flow.step, .failed(LibraryImportProblem.tooLarge(LibraryImportContract.defaultMaximumBytes).errorDescription!))
    }

    func testADirectAudioLinkReachesReview() async throws {
        LibraryImportDownload.testProtocolClasses = [StubProtocol.self]
        let bytes = try Data(contentsOf: try fixture())
        StubProtocol.set(status: 200, headers: ["Content-Type": "application/octet-stream"], body: bytes)
        let flow = flow()
        await flow.open(link: "https://files.example/downloads/Variatio%204")
        XCTAssertEqual(flow.step, .review)
        XCTAssertEqual(flow.candidate?.format, .mp3)
        XCTAssertEqual(flow.candidate?.originalName.hasSuffix(".mp3"), true, "a name without an extension gets the sniffed one")
    }

    // MARK: - Matching

    func testATitleAloneIsANamesakeNotAMatch() {
        let songs = [NavidromeSong(id: "x", title: "Intro", artist: "Band", album: "LP", duration: 60, coverArtID: nil)]
        XCTAssertNil(LibraryImportMatch.best(in: songs, titles: ["Intro"], artists: ["Other"], albums: ["Else"], durationSeconds: 200))
        XCTAssertEqual(LibraryImportMatch.best(in: songs, titles: ["intro"], artists: ["BAND"], albums: [], durationSeconds: nil)?.id, "x")
        XCTAssertEqual(LibraryImportMatch.best(in: songs, titles: ["Intro"], artists: [], albums: [], durationSeconds: 61.4)?.id, "x")
    }
}

// MARK: - Fakes

private final class FakeServer: LibraryImportServer, @unchecked Sendable {
    struct Upload { var title: String; var artist: String; var album: String; var track: Int? }
    let statusAnswer: LibraryImportServerStatus?
    var known: [String: String] = [:]
    var uploads: [Upload] = []
    var scanError: String?
    var uploadError: LibraryImportProblem?

    var uploadGate: (() async -> Void)?

    init(status: LibraryImportServerStatus? = .init(enabled: true, writable: true, folder: "Baton Uploads",
                                                     maximumBytes: 100 * 1024 * 1024, reason: nil,
                                                     musicServer: "https://music.example")) {
        statusAnswer = status
    }

    func status() async throws -> LibraryImportServerStatus {
        guard let statusAnswer else { throw LibraryImportProblem.serverTooOld }
        return statusAnswer
    }

    func lookup(sha256: String) async throws -> String? { known[sha256] }

    func upload(_ candidate: LibraryImportCandidate, title: String, artist: String, album: String, track: Int?,
                progress: @escaping @Sendable (Double) -> Void) async throws -> LibraryImportUploadResult {
        if let uploadError { throw uploadError }
        // Like a server that had already taken the whole file when the cancel came.
        if let uploadGate { await uploadGate() }
        uploads.append(Upload(title: title, artist: artist, album: album, track: track))
        progress(1)
        let parts = LibraryImportContract.relativePath(artist: artist, album: album, title: title, track: track, format: candidate.format)
        return LibraryImportUploadResult(duplicate: false, path: (["Baton Uploads"] + parts).joined(separator: "/"),
                                         scanRequested: scanError == nil, scanError: scanError)
    }
}

private final class FakeLibrary: LibraryImportLibrary, @unchecked Sendable {
    var scans: [Bool] = [false]
    var scanPolls = 0
    var searches = 0
    var songs: [NavidromeSong] = []
    var origin: String? = "https://music.example"

    func scanStatus() async throws -> NavidromeScanStatus {
        defer { scanPolls += 1 }
        return NavidromeScanStatus(scanning: scans.isEmpty ? false : scans.removeFirst())
    }

    func searchSongs(_ query: String) async throws -> [NavidromeSong] {
        searches += 1
        return songs.filter { LibraryImportContract.matchKey($0.title).contains(LibraryImportContract.matchKey(query)) }
    }

    var serverOrigin: String? { origin }
}

/// One canned answer for every request, for the link tests.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answer: (Int, [String: String], Data) = (200, [:], Data())

    static func set(status: Int, headers: [String: String], body: Data) { lock.withLock { answer = (status, headers, body) } }
    static func reset() { set(status: 200, headers: [:], body: Data()) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, headers, body) = Self.lock.withLock { Self.answer }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
