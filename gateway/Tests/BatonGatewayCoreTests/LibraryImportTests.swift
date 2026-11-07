import BatonMCPProtocol
import BatonSubsonicModels
import Crypto
import Foundation
import XCTest
@testable import BatonGatewayCore

#if canImport(Glibc)
import Glibc
private let clientSocketType = Int32(SOCK_STREAM.rawValue)
#else
import Darwin
private let clientSocketType = SOCK_STREAM
#endif

/// Add music on the Baton server (`specs/add-music.md`): the setting, auth, the
/// size cap, path traversal, no-overwrite, duplicates, permissions and the scan against a fake
/// Subsonic.
final class LibraryImportTests: XCTestCase {
    private let token = "correct-horse"
    private var base: URL!
    private var music: URL!
    private var importRoot: URL!
    private var staging: URL!
    private var listener: POSIXTransport.Listener?

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("baton-import-tests-\(UUID().uuidString)", isDirectory: true)
        music = base.appendingPathComponent("music", isDirectory: true)
        importRoot = music.appendingPathComponent("Baton Uploads", isDirectory: true)
        staging = base.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        listener?.stop()
        listener = nil
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - Fixtures

    /// The bytes of a "FLAC" file: a real signature and enough body to hash.
    private func flacBytes(_ seed: String = "a") -> Data { Data("fLaC".utf8) + Data(repeating: 0x22, count: 64) + Data(seed.utf8) }

    private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private final class FetchRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var answer: (Data, Int) = (Data(#"{"subsonic-response":{"status":"ok","scanStatus":{"scanning":true,"count":0}}}"#.utf8), 200)
        func record(_ url: URL) -> (Data, Int) { lock.withLock { urls.append(url); return answer } }
        var all: [URL] { lock.withLock { urls } }
    }

    private func service(enabled: Bool = true, maximumBytes: Int = 1024 * 1024,
                         recorder: FetchRecorder = FetchRecorder(),
                         signIn: LibraryImportService.ScanSignIn? = .init(user: "gateway", password: "sesame"),
                         musicServer: String = "http://navidrome.lan:4533") -> LibraryImportService {
        LibraryImportService(
            config: .init(directory: enabled ? importRoot : nil, maximumBytes: maximumBytes),
            token: token,
            indexURL: base.appendingPathComponent("library-imports.json"),
            musicServer: URL(string: musicServer)!,
            scanSignIn: signIn,
            makeSalt: { "c19b2d" },
            fetch: { url in recorder.record(url) })
    }

    private func stage(_ data: Data) throws -> URL {
        let url = staging.appendingPathComponent("upload-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    private func request(digest: String?, format: String? = "flac", title: String? = "Hells Bells",
                         artist: String? = "AC/DC", album: String? = "Back in Black", track: String? = "1",
                         auth: String? = nil, token: String? = nil,
                         length: Int = 0) -> StreamingUpload.Request {
        var headers: [String: String] = ["content-length": String(length)]
        headers["authorization"] = "Bearer \(token ?? self.token)"
        if let digest { headers["x-baton-sha256"] = digest }
        if let format { headers["x-baton-format"] = format }
        if let title { headers["x-baton-title"] = LibraryImportContract.headerEncode(title) }
        if let artist { headers["x-baton-artist"] = LibraryImportContract.headerEncode(artist) }
        if let album { headers["x-baton-album"] = LibraryImportContract.headerEncode(album) }
        if let track { headers["x-baton-track"] = track }
        if let auth { headers["x-baton-music-auth"] = auth }
        return StreamingUpload.Request(method: "PUT", path: "/v1/library/import", headers: headers, contentLength: length)
    }

    private func status(_ data: Data) -> String {
        let text = String(decoding: data.prefix(64), as: UTF8.self)
        return (text.components(separatedBy: "\r\n").first ?? "").replacingOccurrences(of: "HTTP/1.1 ", with: "")
    }

    private func body(_ data: Data) -> [String: Any] {
        guard let range = data.range(of: Data("\r\n\r\n".utf8)) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data[range.upperBound...]) as? [String: Any]) ?? [:]
    }

    /// Every regular file under the music folder, relative to it.
    private func filesInMusic() -> [String] {
        let enumerator = FileManager.default.enumerator(at: music, includingPropertiesForKeys: [.isRegularFileKey])
        var out: [String] = []
        let prefix = music.resolvingSymlinksInPath().path + "/"
        while let url = enumerator?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                out.append(url.resolvingSymlinksInPath().path.replacingOccurrences(of: prefix, with: ""))
            }
        }
        return out.sorted()
    }

    // MARK: - The setting

    func testOffByDefaultEveryRouteSaysSo() async throws {
        let (config, problem) = LibraryImportService.Config.load([:])
        XCTAssertNil(config.directory)
        XCTAssertNil(problem)

        let off = service(enabled: false)
        let state = body(await off.status())
        XCTAssertEqual(state["enabled"] as? Bool, false)
        XCTAssertNotNil(state["reason"] as? String)

        let lookup = await off.lookup(String(repeating: "a", count: 64))
        XCTAssertEqual(status(lookup), "404 Not Found")
        XCTAssertEqual(body(lookup)["code"] as? String, "disabled")

        let data = flacBytes()
        let staged = try stage(data)
        let upload = await off.handleUpload(request(digest: hex(data), length: data.count), staged)
        XCTAssertEqual(status(upload), "404 Not Found")
        XCTAssertEqual(body(upload)["code"] as? String, "disabled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "a refused upload must not leave its staged file")
        XCTAssertEqual(filesInMusic(), [])
    }

    func testConfigReadsAbsolutePathsAndCapsTheSize() {
        let on = LibraryImportService.Config.load(["BATON_IMPORT_DIRECTORY": "/music/Baton Uploads", "BATON_IMPORT_MAX_BYTES": "999999999999"])
        XCTAssertEqual(on.config.directory?.path, "/music/Baton Uploads")
        XCTAssertEqual(on.config.maximumBytes, LibraryImportContract.maximumAllowedBytes)
        XCTAssertNotNil(on.problem)
        let relative = LibraryImportService.Config.load(["BATON_IMPORT_DIRECTORY": "music/x"])
        XCTAssertNil(relative.config.directory, "a relative path is refused rather than resolved against /")
        XCTAssertNotNil(relative.problem)
    }

    func testStatusMakesTheFolderAndReportsItWritable() async throws {
        let state = body(await service().status())
        XCTAssertEqual(state["enabled"] as? Bool, true)
        XCTAssertEqual(state["writable"] as? Bool, true)
        XCTAssertEqual(state["folder"] as? String, "Baton Uploads")
        XCTAssertEqual(state["maxBytes"] as? Int, 1024 * 1024)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: importRoot.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    func testStatusSaysWhenTheFolderCannotBeWritten() async throws {
        try FileManager.default.createDirectory(at: importRoot, withIntermediateDirectories: true)
        chmod(importRoot.path, 0o555)
        defer { chmod(importRoot.path, 0o755) }
        try XCTSkipIf(access(importRoot.path, W_OK) == 0, "running as a user that ignores permissions")
        let state = body(await service().status())
        XCTAssertEqual(state["writable"] as? Bool, false)
        let data = flacBytes()
        let upload = await service().handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "500 Internal Server Error")
        XCTAssertEqual(body(upload)["code"] as? String, "notWritable")
    }

    /// The reason in the message is the failing call's, not that of the clean-up after it: an
    /// album folder that cannot be written says "Permission denied", where the unlink of the part
    /// file that never got there used to overwrite it with "No such file".
    func testAFolderThatCannotBeWrittenSaysWhy() async throws {
        let album = importRoot.appendingPathComponent("AC_DC/Back in Black")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        chmod(album.path, 0o555)
        defer { chmod(album.path, 0o755) }
        try XCTSkipIf(access(album.path, W_OK) == 0, "running as a user that ignores permissions")
        let data = flacBytes()
        let upload = await service().handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "500 Internal Server Error")
        XCTAssertEqual(body(upload)["code"] as? String, "notWritable")
        let message = try XCTUnwrap(body(upload)["error"] as? String)
        XCTAssertTrue(message.contains(String(cString: strerror(EACCES))), message)
        XCTAssertEqual(filesInMusic(), [])
    }

    // MARK: - Auth and validation

    func testABadTokenIsRefusedAndNothingIsKept() async throws {
        let data = flacBytes()
        let staged = try stage(data)
        let upload = await service().handleUpload(request(digest: hex(data), token: "wrong", length: data.count), staged)
        XCTAssertEqual(status(upload), "401 Unauthorized")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(filesInMusic(), [])
    }

    func testABadTokenIsAnsweredInTheSpecErrorShape() async throws {
        let data = flacBytes()
        let upload = await service().handleUpload(request(digest: hex(data), token: "wrong", length: data.count), try stage(data))
        XCTAssertEqual(body(upload)["code"] as? String, "unauthorized")
        XCTAssertNotNil(body(upload)["error"] as? String)
    }

    /// A credential in the request never reaches a music server: the scan is signed with the
    /// Baton server's own sign-in (review finding 1).
    func testAMusicSignInSentWithTheUploadIsIgnored() async throws {
        let recorder = FetchRecorder()
        let data = flacBytes()
        _ = await service(recorder: recorder).handleUpload(
            request(digest: hex(data), auth: "u=visitor&t=stolen&s=salt", length: data.count), try stage(data))
        for url in recorder.all {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertFalse(items.contains { $0.value == "visitor" || $0.value == "stolen" }, "\(url)")
        }
    }

    func testTheRoutesNeedTheToken() async throws {
        let router = Router(token: token, routes: service().routes())
        let anonymous = HTTPRequestMessage(method: "GET", path: "/v1/library/import", query: [:], headers: [:], body: Data())
        let anonymousStatus = await router.dispatch(anonymous)
        XCTAssertEqual(status(anonymousStatus), "401 Unauthorized")
        let signedIn = HTTPRequestMessage(method: "GET", path: "/v1/library/import", query: [:],
                                          headers: ["authorization": "Bearer \(token)"], body: Data())
        let signedInStatus = await router.dispatch(signedIn)
        XCTAssertEqual(status(signedInStatus), "200 OK")
        let lookup = HTTPRequestMessage(method: "GET", path: "/v1/library/import/\(String(repeating: "b", count: 64))",
                                        query: [:], headers: [:], body: Data())
        let lookupStatus = await router.dispatch(lookup)
        XCTAssertEqual(status(lookupStatus), "401 Unauthorized")
    }

    func testADamagedOrMislabelledFileIsRefused() async throws {
        let data = flacBytes()
        let mismatch = await service().handleUpload(request(digest: String(repeating: "0", count: 64), length: data.count),
                                                    try stage(data))
        XCTAssertEqual(status(mismatch), "422 Unprocessable Entity")

        let page = Data("<!DOCTYPE html><html><body>not audio</body></html>".utf8)
        let html = await service().handleUpload(request(digest: hex(page), format: "mp3", length: page.count),
                                                try stage(page))
        XCTAssertEqual(status(html), "415 Unsupported Media Type")

        let exe = await service().handleUpload(request(digest: hex(data), format: "sh", length: data.count),
                                               try stage(data))
        XCTAssertEqual(status(exe), "415 Unsupported Media Type", "the extension comes from the allowlist only")

        let noDigest = await service().handleUpload(request(digest: nil, length: data.count), try stage(data))
        XCTAssertEqual(status(noDigest), "400 Bad Request")
        XCTAssertEqual(filesInMusic(), [])
    }

    func testTheServiceEnforcesItsOwnSizeCapToo() async throws {
        let data = flacBytes() + Data(repeating: 1, count: 2048)
        let upload = await service(maximumBytes: 1024).handleUpload(request(digest: hex(data), length: data.count),
                                                                     try stage(data))
        XCTAssertEqual(status(upload), "413 Payload Too Large")
        XCTAssertEqual(filesInMusic(), [])
    }

    // MARK: - Where it lands

    func testAnImportLandsUnderArtistAndAlbumWithSanePermissions() async throws {
        let data = flacBytes()
        let upload = await service().handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "201 Created")
        let answer = body(upload)
        XCTAssertEqual(answer["status"] as? String, "added")
        XCTAssertEqual(answer["path"] as? String, "Baton Uploads/AC_DC/Back in Black/01 Hells Bells.flac")
        XCTAssertEqual(filesInMusic(), ["Baton Uploads/AC_DC/Back in Black/01 Hells Bells.flac"])
        let file = importRoot.appendingPathComponent("AC_DC/Back in Black/01 Hells Bells.flac")
        XCTAssertEqual(try Data(contentsOf: file), data)
        func mode(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int) ?? -1 }
        XCTAssertEqual(mode(file), 0o644)
        XCTAssertEqual(mode(file.deletingLastPathComponent()), 0o755)
        XCTAssertEqual(mode(file.deletingLastPathComponent().deletingLastPathComponent()), 0o755)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
            .contains { $0.hasSuffix(".part") }, "no part file is left behind")
    }

    func testTagsCannotTraverseOutOfTheImportFolder() async throws {
        let hostile: [(String, String, String)] = [
            ("../../..", "..", "../../etc/passwd"),
            ("/etc", "/", "/x"),
            ("..\\..", ".", "."),
            ("\u{0}..", "a/../../b", "..\u{2028}.."),
        ]
        for (index, tags) in hostile.enumerated() {
            let data = flacBytes("\(index)")
            let upload = await service().handleUpload(
                request(digest: hex(data), title: tags.2, artist: tags.0, album: tags.1, track: nil, length: data.count),
                try stage(data))
            XCTAssertEqual(status(upload), "201 Created", "\(tags)")
        }
        let files = filesInMusic()
        XCTAssertEqual(files.count, hostile.count)
        for file in files {
            XCTAssertTrue(file.hasPrefix("Baton Uploads/"), file)
            XCTAssertFalse(file.components(separatedBy: "/").contains(".."), file)
            XCTAssertEqual(file.components(separatedBy: "/").count, 4, "always Uploads/Artist/Album/File: \(file)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent("etc").path))
    }

    func testASymlinkInsideTheFolderCannotCarryAnImportOutside() async throws {
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: importRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: importRoot.appendingPathComponent("AC_DC"), withDestinationURL: outside)
        let data = flacBytes()
        let upload = await service().handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "500 Internal Server Error")
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: outside.path), [], "nothing is written through the link")
    }

    func testAnExistingFileIsNeverOverwritten() async throws {
        let folder = importRoot.appendingPathComponent("AC_DC/Back in Black", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = Data("the owner's own file".utf8)
        try original.write(to: folder.appendingPathComponent("01 Hells Bells.flac"))

        let first = flacBytes("one")
        let second = flacBytes("two")
        let a = await service().handleUpload(request(digest: hex(first), length: first.count), try stage(first))
        let b = await service().handleUpload(request(digest: hex(second), length: second.count), try stage(second))
        XCTAssertEqual(body(a)["path"] as? String, "Baton Uploads/AC_DC/Back in Black/01 Hells Bells (2).flac")
        XCTAssertEqual(body(b)["path"] as? String, "Baton Uploads/AC_DC/Back in Black/01 Hells Bells (3).flac")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("01 Hells Bells.flac")), original)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("01 Hells Bells (2).flac")), first)
    }

    func testTheSameBytesTwiceAreADuplicateAndLookupFindsThem() async throws {
        let imports = service()
        let data = flacBytes()
        let digest = hex(data)
        let notYet = await imports.lookup(digest)
        XCTAssertEqual(status(notYet), "404 Not Found")
        XCTAssertEqual(body(notYet)["code"] as? String, "unknown")

        _ = await imports.handleUpload(request(digest: digest, length: data.count), try stage(data))
        let again = await imports.handleUpload(request(digest: digest, title: "Other", length: data.count), try stage(data))
        XCTAssertEqual(status(again), "200 OK")
        XCTAssertEqual(body(again)["status"] as? String, "duplicate")
        XCTAssertEqual(filesInMusic().count, 1)

        let found = await imports.lookup(digest)
        XCTAssertEqual(body(found)["path"] as? String, "Baton Uploads/AC_DC/Back in Black/01 Hells Bells.flac")
        // A restart reads the index back.
        let reopened = await service().lookup(digest)
        XCTAssertEqual(status(reopened), "200 OK")
        let bad = await imports.lookup("../../etc")
        XCTAssertEqual(status(bad), "400 Bad Request")
    }

    // MARK: - The scan, against a fake Subsonic

    /// The scan is signed with the Baton server's own sign-in. The expected token is the
    /// worked example from the Subsonic API documentation: password "sesame", salt "c19b2d".
    func testTheScanUsesTheBatonServersOwnSignInOnItsOwnMusicServer() async throws {
        let recorder = FetchRecorder()
        let data = flacBytes()
        let upload = await service(recorder: recorder).handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "201 Created")
        XCTAssertEqual((body(upload)["scan"] as? [String: Any])?["requested"] as? Bool, true)
        let url = try XCTUnwrap(recorder.all.first)
        XCTAssertEqual(recorder.all.count, 1)
        XCTAssertEqual(url.host, "navidrome.lan", "the scan goes to NAVIDROME_URL, never an address the request names")
        XCTAssertEqual(url.path, "/rest/startScan.view")
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["u"], "gateway")
        XCTAssertEqual(query["s"], "c19b2d")
        XCTAssertEqual(query["t"], "26719a1196d2a940705a59634eb18eab")
        XCTAssertNil(query["p"], "the password itself never travels")
    }

    func testWithoutItsOwnSignInTheServerSavesAndSaysTheScanWasNotAsked() async throws {
        let recorder = FetchRecorder()
        let data = flacBytes()
        let upload = await service(recorder: recorder, signIn: nil).handleUpload(request(digest: hex(data), length: data.count), try stage(data))
        XCTAssertEqual(status(upload), "201 Created")
        XCTAssertEqual((body(upload)["scan"] as? [String: Any])?["requested"] as? Bool, false)
        XCTAssertEqual(recorder.all, [])
        XCTAssertEqual(filesInMusic().count, 1)
    }

    func testStatusNamesTheMusicServerAsANormalisedOrigin() async throws {
        let state = body(await service(musicServer: "HTTP://Navidrome.LAN:4533/rest/").status())
        XCTAssertEqual(state["musicServer"] as? String, "http://navidrome.lan:4533")
    }

    func testARefusedScanStillKeepsTheFileAndSaysWhy() async throws {
        let recorder = FetchRecorder()
        recorder.answer = (Data(#"{"subsonic-response":{"status":"failed","error":{"code":50,"message":"User not authorized"}}}"#.utf8), 200)
        let data = flacBytes()
        let upload = await service(recorder: recorder).handleUpload(request(digest: hex(data), length: data.count),
                                                                     try stage(data))
        XCTAssertEqual(status(upload), "201 Created")
        let scan = body(upload)["scan"] as? [String: Any]
        XCTAssertEqual(scan?["requested"] as? Bool, false)
        XCTAssertEqual(scan?["error"] as? String, "The music server refused to scan: User not authorized")
        XCTAssertEqual(filesInMusic().count, 1)
    }

    // MARK: - Through a real transport

    // MARK: - Only an authorised caller is streamed (review finding 3)

    func testOnlyATokenHolderIsStreamedAndOnlyWhileImportingIsOn() {
        func head(_ token: String?) -> StreamingUpload.Request {
            var headers = ["content-length": "100000000"]
            if let token { headers["authorization"] = "Bearer \(token)" }
            return StreamingUpload.Request(method: "PUT", path: "/v1/library/import", headers: headers, contentLength: 100_000_000)
        }
        XCTAssertTrue(service().streams(head(token)))
        XCTAssertFalse(service().streams(head(nil)), "no token, no staging")
        XCTAssertFalse(service().streams(head("wrong")))
        XCTAssertFalse(service(enabled: false).streams(head(token)), "importing off, no staging")
        XCTAssertTrue(service().streamingPredicate(StreamingUpload.Request(method: "PUT", path: "/v1/files/abcd",
                                                                          headers: [:], contentLength: 5)),
                      "parked files still stream as before")
    }

    /// Over real sockets with the service's own predicate and cap, the wiring `main.swift` uses.
    func testOverRealSocketsAnUnauthenticatedImportStagesNothing() throws {
        let imports = service(maximumBytes: 4096)
        let port = try startTransport(imports)
        // Headers promising a large body, then nothing more: the streaming path would reserve
        // staging for it at once.
        let fd = try Self.openClient(port)
        defer { close(fd) }
        Self.transmit(fd, Data("PUT /v1/library/import HTTP/1.1\r\nHost: x\r\nContent-Length: 4000\r\n\r\nfLaC".utf8))
        Thread.sleep(forTimeInterval: 0.3)
        let staged = ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).filter { $0.hasPrefix("upload-") }
        XCTAssertEqual(staged, [], "an unauthenticated import must not reserve staging space")
    }

    /// Async, with the socket off the main thread: the router behind the buffered path runs on
    /// the main actor.
    func testOverRealSocketsTheRefusalsComeFromTheBufferedPath() async throws {
        let port = try startTransport(service())
        let small = Data("PUT /v1/library/import HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nfLaC".utf8)
        let anonymous = try await Task.detached { [port, small] in try LibraryImportTests.exchange(port, small) }.value
        XCTAssertTrue(anonymous.hasPrefix("HTTP/1.1 401"), anonymous)
        listener?.stop()
        let offPort = try startTransport(service(enabled: false))
        let signedIn = Data("PUT /v1/library/import HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: 4\r\n\r\nfLaC".utf8)
        let off = try await Task.detached { [offPort, signedIn] in try LibraryImportTests.exchange(offPort, signedIn) }.value
        XCTAssertTrue(off.hasPrefix("HTTP/1.1 404"), off)
        XCTAssertTrue(off.contains("\"disabled\""), off)
    }

    /// The route's own cap is checked from the declared length before a byte of body is read,
    /// the parked-file cap is untouched, and the request log carries no tag or credential.
    func testOverRealSocketsTheCapIsPerRouteAndTheLogIsPayloadFree() throws {
        let lines = LockedLines()
        let port = try startTransport(service(maximumBytes: 4096), log: { lines.append($0) })
        // 2 KB, under the 4 KB import cap.
        let data = flacBytes() + Data(repeating: 7, count: 2000)
        let head = "PUT /v1/library/import HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nUser-Agent: Baton/1.0\r\n"
            + "X-Baton-SHA256: \(hex(data))\r\nX-Baton-Format: flac\r\nX-Baton-Title: Secret%20Song\r\n"
            + "X-Baton-Artist: Private%20Artist\r\nContent-Length: \(data.count)\r\n\r\n"
        let answer = try Self.exchange(port, Data(head.utf8) + data)
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 201"), answer)
        let big = "PUT /v1/library/import HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(token)\r\nContent-Length: 999999\r\n\r\n"
        XCTAssertTrue(try Self.exchange(port, Data(big.utf8)).hasPrefix("HTTP/1.1 413"))
        let parkedHead = StreamingUpload.Request(method: "PUT", path: "/v1/files/abcd", headers: [:], contentLength: 1)
        XCTAssertEqual(service(maximumBytes: 4096).bodyLimit(parkedHead), FileStore.defaultMaximumFileBytes,
                       "parked files keep their own cap")

        let log = lines.all.joined(separator: "\n")
        XCTAssertTrue(log.contains("PUT /v1/library/import 201"), log)
        for secret in ["Secret", "Private", "gateway", "sesame", "Hells"] {
            XCTAssertFalse(log.contains(secret), "the log must not carry \(secret): \(log)")
        }
        XCTAssertEqual(filesInMusic().count, 1)
    }

    /// The transport as `main.swift` builds it, with the router behind it for the buffered path.
    private func startTransport(_ imports: LibraryImportService, log: @escaping @Sendable (String) -> Void = { _ in }) throws -> UInt16 {
        let transport = POSIXTransport(stagingDirectory: staging, maximumBodyBytes: 1024,
                                       streamsBody: imports.streamingPredicate,
                                       bodyLimit: imports.bodyLimit,
                                       log: log)
        let router = Router(token: token, routes: imports.routes())
        let started = try transport.start(port: 0, handle: { request in await router.dispatch(request) },
                                          upload: { request, staged in
                                              if LibraryImportService.isUpload(request) { return await imports.handleUpload(request, staged) }
                                              try? FileManager.default.removeItem(at: staged)
                                              return httpResponse(status: "201 Created", body: "{}")
                                          })
        listener = started
        return started.port
    }

    private final class LockedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    private static func exchange(_ port: UInt16, _ payload: Data) throws -> String {
        let fd = try Self.openClient(port)
        defer { close(fd) }
        transmit(fd, payload)
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            out.append(contentsOf: chunk[0 ..< count])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func transmit(_ fd: Int32, _ payload: Data) {
        let bytes = [UInt8](payload)
        _ = bytes.withUnsafeBufferPointer { send(fd, $0.baseAddress, $0.count, 0) }
    }

    private static func openClient(_ port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, clientSocketType, 0)
        try XCTSkipIf(fd < 0, "could not open a client socket")
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected >= 0 else { close(fd); throw XCTSkip("could not connect to the test transport") }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
}
