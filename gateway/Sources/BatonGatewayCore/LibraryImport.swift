import BatonMCPProtocol
import BatonSubsonicModels
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// "Add a track to my library" on the Baton server (`specs/add-music.md`).
///
/// Navidrome has no upload command, so a track joins the library by landing in the folder
/// Navidrome scans. This writes an uploaded file under the configured import folder, as
/// `<folder>/<Artist>/<Album>/<NN Title>.<ext>`, and asks Navidrome to rescan with this server's own
/// `NAVIDROME_USER` sign-in. A sign-in the app might send is never used: a token issued for the
/// app's music server must not be replayed at this one, which may be a different server (review of
/// An internal task). `GET /v1/library/import` names this server's music server so the app can offer
/// the library only when it is the one the app plays from.
///
/// **Off unless `BATON_IMPORT_DIRECTORY` is set**, the rule for everything self-hosted in Baton.
/// Every route answers that it is off rather than 404ing as if it did not exist, so the app can
/// tell "not set up" from "a Baton server too old to know".
///
/// **The server never fetches a link.** The app does, and uploads the bytes, so nothing here ever
/// dials an address a request names: the scan goes to this server's own `NAVIDROME_URL`.
///
/// An actor, because the work is file I/O (a cross-volume move of up to 200 MB) that must not
/// hold the main actor every other route runs on, and the import index is state two uploads could
/// otherwise race on.
public actor LibraryImportService {

    public struct Config: Sendable, Equatable {
        /// The folder imports land in, or nil when importing is off.
        public var directory: URL?
        public var maximumBytes: Int

        public init(directory: URL?, maximumBytes: Int = LibraryImportContract.defaultMaximumBytes) {
            self.directory = directory
            self.maximumBytes = min(max(1, maximumBytes), LibraryImportContract.maximumAllowedBytes)
        }

        /// `BATON_IMPORT_DIRECTORY` and `BATON_IMPORT_MAX_BYTES`, and a sentence for the start-up
        /// log when either was set to something unusable.
        public static func load(_ env: [String: String]) -> (config: Config, problem: String?) {
            let raw = (env["BATON_IMPORT_DIRECTORY"] ?? "").trimmingCharacters(in: .whitespaces)
            var problem: String?
            var directory: URL?
            if !raw.isEmpty {
                if raw.hasPrefix("/") {
                    directory = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
                } else {
                    problem = "BATON_IMPORT_DIRECTORY must be an absolute path; importing is off"
                }
            }
            var maximum = LibraryImportContract.defaultMaximumBytes
            if let text = env["BATON_IMPORT_MAX_BYTES"], !text.isEmpty {
                if let value = Int(text), value > 0 {
                    if value > LibraryImportContract.maximumAllowedBytes {
                        problem = "BATON_IMPORT_MAX_BYTES is above the 200 MB ceiling; using 200 MB"
                    }
                    maximum = value
                } else {
                    problem = "BATON_IMPORT_MAX_BYTES is not a positive number; using 100 MB"
                }
            }
            return (Config(directory: directory, maximumBytes: maximum), problem)
        }
    }

    /// One GET to the music server, answering the body and the HTTP status. Injected so the scan
    /// can be tested against a fake Subsonic without a socket.
    public typealias Fetch = @Sendable (URL) async throws -> (Data, Int)

    struct IndexEntry: Codable, Equatable {
        var path: String
        var addedAt: Date
    }

    /// The Baton server's own music-server sign-in, used for `startScan` and nothing else.
    public struct ScanSignIn: Sendable {
        public var user: String
        public var password: String
        public init(user: String, password: String) {
            self.user = user
            self.password = password
        }
    }

    public nonisolated let config: Config
    private nonisolated let token: String
    private let indexURL: URL
    private let musicServer: URL?
    private let scanSignIn: ScanSignIn?
    private let makeSalt: @Sendable () -> String
    private let fetch: Fetch
    private var index: [String: IndexEntry]

    public init(config: Config, token: String, indexURL: URL, musicServer: URL?, scanSignIn: ScanSignIn?,
                makeSalt: @escaping @Sendable () -> String = LibraryImportService.randomSalt,
                fetch: @escaping Fetch = LibraryImportService.fetchWithURLSession) {
        self.config = config
        self.token = token
        self.indexURL = indexURL
        self.musicServer = musicServer
        self.scanSignIn = scanSignIn
        self.makeSalt = makeSalt
        self.fetch = fetch
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        index = (try? Data(contentsOf: indexURL)).flatMap { try? decoder.decode([String: IndexEntry].self, from: $0) } ?? [:]
    }

    /// The line the start-up log prints.
    public nonisolated var summary: String {
        guard let directory = config.directory else { return "library import: off (BATON_IMPORT_DIRECTORY not set)" }
        return "library import: on (\(directory.path), max \(config.maximumBytes / 1_048_576) MB)"
    }

    // MARK: - Routing

    /// The upload the transport streams to disk before calling `handleUpload`.
    public nonisolated static func isUpload(_ request: StreamingUpload.Request) -> Bool {
        request.method == "PUT" && request.path == LibraryImportContract.statusPath
    }

    /// Whether the transport streams this request to disk: the import route, **only** while
    /// importing is on and only for a caller holding the token (review finding 3). Anything else
    /// takes the buffered path, which holds at most 1 MB in memory and stages nothing, and is
    /// answered there: 401 by the router without the token, 404 when importing is off.
    public nonisolated func streams(_ head: StreamingUpload.Request) -> Bool {
        Self.isUpload(head) && config.directory != nil
            && BatonMCPAuth.constantTimeEquals(head.bearerToken ?? "", token)
    }

    /// The transport's predicate for the whole gateway: parked files, books, and imports as above.
    public nonisolated var streamingPredicate: StreamingPredicate {
        { head in isStreamingUpload(head) || self.streams(head) }
    }

    /// The body cap per streamed request: this route's own, the parked-file cap for the rest.
    public nonisolated var bodyLimit: BodyLimit {
        let imports = config.maximumBytes
        return { head in Self.isUpload(head) ? imports : FileStore.defaultMaximumFileBytes }
    }

    public nonisolated func routes() -> [Router.Route] {
        [
            Router.Route(methods: ["GET"], pattern: .exact(LibraryImportContract.statusPath),
                         handler: { _, _ in await self.status() }),
            // A PUT reaches the router only when it was not streamed: importing is off (the
            // router has already checked the token).
            Router.Route(methods: ["PUT"], pattern: .exact(LibraryImportContract.statusPath),
                         handler: { _, _ in await self.unstreamedUpload() }),
            Router.Route(methods: ["GET"], pattern: .prefix(LibraryImportContract.lookupPrefix),
                         handler: { _, digest in await self.lookup(digest) }),
        ]
    }

    // MARK: - Status and lookup

    public func status() -> Data {
        guard let directory = config.directory else {
            return json("200 OK", [
                "enabled": false,
                "reason": "Adding music is off on this Baton server. Set BATON_IMPORT_DIRECTORY to a folder inside your music folder to turn it on.",
            ])
        }
        var body: [String: Any] = [
            "enabled": true,
            // Which music server the import lands in, as an origin the app compares with its own.
            "musicServer": musicServer.flatMap(LibraryImportContract.origin(of:)) ?? "",
            "folder": directory.lastPathComponent,
            "maxBytes": config.maximumBytes,
            "formats": LibraryImportContract.Format.allCases.map(\.rawValue),
        ]
        if let problem = prepareRoot() {
            body["writable"] = false
            body["reason"] = problem
        } else {
            body["writable"] = true
        }
        return json("200 OK", body)
    }

    public func lookup(_ digest: String) -> Data {
        guard let root = config.directory else { return disabled() }
        guard LibraryImportContract.isDigest(digest) else {
            return failure("400 Bad Request", "badDigest", "That is not a SHA-256 digest.")
        }
        guard let entry = index[digest], FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.path).path) else {
            return failure("404 Not Found", "unknown", "This Baton server has not imported that file.")
        }
        return json("200 OK", ["path": displayPath(entry.path), "sha256": digest])
    }

    // MARK: - Upload

    func unstreamedUpload() -> Data {
        config.directory == nil ? disabled()
            : failure("400 Bad Request", "badRequest", "The upload could not be read.")
    }

    /// Publish an import the transport has already streamed to `staged`.
    ///
    /// Authenticated here, as `PUT /v1/files` is, and the staged file is removed on every path
    /// that does not move it into the music folder.
    public func handleUpload(_ request: StreamingUpload.Request, _ staged: URL) async -> Data {
        func fail(_ response: Data) -> Data {
            try? FileManager.default.removeItem(at: staged)
            return response
        }
        guard BatonMCPAuth.constantTimeEquals(request.bearerToken ?? "", token) else {
            return fail(failure("401 Unauthorized", "unauthorized", "The Baton server token was not accepted."))
        }
        guard let root = config.directory else { return fail(disabled()) }
        let digest = request.header(LibraryImportContract.digestHeader)?.lowercased()
        guard let digest, LibraryImportContract.isDigest(digest) else {
            return fail(failure("400 Bad Request", "badDigest", "The upload needs its SHA-256 digest in X-Baton-SHA256."))
        }
        guard let format = request.header(LibraryImportContract.formatHeader).flatMap(LibraryImportContract.Format.init(fileExtension:)) else {
            return fail(failure("415 Unsupported Media Type", "unsupportedFormat",
                                "Baton adds MP3, M4A, AAC, FLAC, Ogg, Opus, WAV and AIFF files."))
        }
        // The size was checked against the declared length before the body was read; this is
        // the same rule for a transport that was not told this route's own limit.
        let size = (try? FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? Int) ?? 0
        guard size <= config.maximumBytes else {
            return fail(failure("413 Payload Too Large", "tooLarge", "The file is larger than this Baton server accepts (\(config.maximumBytes / 1_048_576) MB)."))
        }
        guard let actual = Self.sha256(of: staged), actual == digest else {
            return fail(failure("422 Unprocessable Entity", "digestMismatch",
                                "The file arrived damaged and was not kept. Try again."))
        }
        guard let head = Self.head(of: staged), LibraryImportContract.sniff(head, extensionHint: format.rawValue) == format else {
            return fail(failure("415 Unsupported Media Type", "unsupportedFormat",
                                "That file is not a \(format.displayName) audio file."))
        }
        if let entry = index[digest], FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.path).path) {
            try? FileManager.default.removeItem(at: staged)
            return json("200 OK", ["status": "duplicate", "path": displayPath(entry.path), "sha256": digest,
                                   "scan": ["requested": false]])
        }
        if let problem = prepareRoot() {
            return fail(failure("500 Internal Server Error", "notWritable", problem))
        }

        let parts = LibraryImportContract.relativePath(
            artist: LibraryImportContract.headerDecode(request.header(LibraryImportContract.artistHeader)),
            album: LibraryImportContract.headerDecode(request.header(LibraryImportContract.albumHeader)),
            title: LibraryImportContract.headerDecode(request.header(LibraryImportContract.titleHeader)),
            track: request.header(LibraryImportContract.trackHeader).flatMap { Int($0) },
            format: format)
        let written: String
        switch place(staged, in: root, parts: parts) {
        case let .placed(relative): written = relative
        case let .failed(response): return fail(response)
        }

        index[digest] = IndexEntry(path: written, addedAt: Date())
        saveIndex()

        let scan = await startScan()
        return json("201 Created", ["status": "added", "path": displayPath(written), "sha256": digest, "scan": scan])
    }

    enum Placement {
        case placed(String)
        case failed(Data)
    }

    /// Move the staged body to its final name, never over an existing file, never through a link.
    ///
    /// Every step is relative to an open folder descriptor: each folder is made with `mkdirat` and
    /// entered with `openat(O_DIRECTORY | O_NOFOLLOW)`, so a symlink planted anywhere under the
    /// import folder is refused rather than followed, and nothing can be swapped in between a
    /// check and a use. The body goes to a hidden `.part` file in the album folder (a rename when
    /// staging is on the same volume, otherwise a copy), then `linkat` gives it its final name.
    /// `linkat` fails with EEXIST when the name is taken, atomically and with no empty placeholder
    /// for a running scan to index (review finding 6); a taken name moves on to " (2)", " (3)" ….
    /// Only on a file system without hard links does it fall back to claiming the name with
    /// `O_CREAT | O_EXCL` and renaming the part onto it.
    func place(_ staged: URL, in root: URL, parts: [String]) -> Placement {
        let outside = failure("500 Internal Server Error", "notWritable",
                              "A folder inside the import folder links somewhere outside it, so nothing was written.")
        // The reason is read where the call failed and passed in: a close or an unlink on the way
        // out would overwrite errno, and the person would be told the wrong thing.
        func notWritable(_ what: String, _ code: Int32) -> Placement {
            if code == ENOSPC { return .failed(failure("507 Insufficient Storage", "full", "The music folder's disk is full.")) }
            return .failed(failure("500 Internal Server Error", "notWritable",
                                   "The Baton server \(what) in its import folder (\(String(cString: strerror(code))))."))
        }
        var folder = open(root.path, O_RDONLY | O_DIRECTORY)
        guard folder >= 0 else { return notWritable("could not open", errno) }
        for component in parts.dropLast() {
            if mkdirat(folder, component, 0o755) == 0 {
                // Made here: the mode is set explicitly rather than left to the umask.
                let made = openat(folder, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if made >= 0 { fchmod(made, 0o755); close(made) }
            } else if errno != EEXIST {
                let code = errno
                close(folder)
                return notWritable("could not make a folder", code)
            }
            let next = openat(folder, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            let code = errno
            close(folder)
            guard next >= 0 else {
                return code == ELOOP || code == ENOTDIR ? .failed(outside) : notWritable("could not open a folder", code)
            }
            folder = next
        }
        defer { close(folder) }

        let part = ".baton-import-\(UUID().uuidString).part"
        if renameat(AT_FDCWD, staged.path, folder, part) != 0 {
            let renameError = errno
            let code = renameError == EXDEV ? Self.copy(staged, into: folder, named: part) : renameError
            guard code == 0 else {
                unlinkat(folder, part, 0)
                return notWritable("could not write the file", code)
            }
            try? FileManager.default.removeItem(at: staged)
        }
        let partFD = openat(folder, part, O_RDONLY | O_NOFOLLOW)
        if partFD >= 0 { fchmod(partFD, 0o644); close(partFD) }

        let fileName = parts.last ?? "Untitled"
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var hardLinks = true
        for attempt in 1 ... 99 {
            let name = attempt == 1 ? fileName : "\(stem) (\(attempt)).\(ext)"
            if hardLinks {
                if linkat(folder, part, folder, name, 0) == 0 {
                    unlinkat(folder, part, 0)
                    return .placed((parts.dropLast() + [name]).joined(separator: "/"))
                }
                if errno == EEXIST { continue }
                guard errno == EPERM || errno == ENOTSUP || errno == EOPNOTSUPP || errno == EMLINK || errno == ENOSYS else {
                    let result = notWritable("could not name the file", errno)
                    unlinkat(folder, part, 0)
                    return result
                }
                hardLinks = false   // and try this same name the other way
            }
            let claim = openat(folder, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o644)
            if claim < 0 {
                if errno == EEXIST { continue }
                let result = notWritable("could not name the file", errno)
                unlinkat(folder, part, 0)
                return result
            }
            close(claim)
            guard renameat(folder, part, folder, name) == 0 else {
                let result = notWritable("could not name the file", errno)
                unlinkat(folder, name, 0)
                unlinkat(folder, part, 0)
                return result
            }
            return .placed((parts.dropLast() + [name]).joined(separator: "/"))
        }
        unlinkat(folder, part, 0)
        return .failed(failure("500 Internal Server Error", "notWritable",
                               "There are already 99 files with that name in the album folder."))
    }

    /// The staged body copied into `folder`, for staging on another volume. Exclusive create,
    /// never through a link. 0 when it was copied, otherwise the reason (an errno), read before
    /// anything is closed.
    static func copy(_ source: URL, into folder: Int32, named name: String) -> Int32 {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: source) } catch { return posixCode(of: error) }
        defer { try? input.close() }
        let fd = openat(folder, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return errno }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            try output.synchronize()
            try output.close()
            return 0
        } catch {
            let code = posixCode(of: error)
            try? output.close()
            return code
        }
    }

    /// The errno inside a Foundation file error. FileHandle throws a Cocoa error on macOS and on
    /// Linux alike, with the POSIX one beneath it; EIO when there is none to read.
    static func posixCode(of error: Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        return EIO
    }

    /// The import folder exists and can be written to, or the sentence that says why not. Made
    /// (0755) when its parent exists, so setting the variable is all a fresh setup needs.
    func prepareRoot() -> String? {
        guard let root = config.directory else { return "Adding music is off on this Baton server." }
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) {
            let parent = root.deletingLastPathComponent()
            guard fileManager.fileExists(atPath: parent.path) else {
                return "The Baton server can't find its import folder's parent (\(parent.path)). Is the music folder mounted?"
            }
            do {
                try fileManager.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
            } catch {
                return "The Baton server can't make its import folder (\(error.localizedDescription))."
            }
        } else if !isDirectory.boolValue {
            return "The Baton server's import folder is a file, not a folder."
        }
        guard access(root.path, W_OK) == 0 else {
            return "The Baton server can't write to its import folder (\(root.path)). Check its permissions."
        }
        return nil
    }

    // MARK: - The scan

    /// Subsonic `startScan` on this server's own music server, with its own sign-in. Navidrome
    /// lets only an admin start a scan; any refusal is reported and the file stays saved.
    func startScan() async -> [String: Any] {
        guard let scanSignIn, !scanSignIn.user.isEmpty, !scanSignIn.password.isEmpty else {
            return ["requested": false, "error": "The Baton server has no music-server sign-in to ask for a scan with."]
        }
        let salt = makeSalt()
        let auth = [URLQueryItem(name: "u", value: scanSignIn.user),
                    URLQueryItem(name: "t", value: Self.subsonicToken(password: scanSignIn.password, salt: salt)),
                    URLQueryItem(name: "s", value: salt)]
        guard let musicServer,
              var components = URLComponents(url: musicServer.appendingPathComponent("rest/startScan.view"),
                                             resolvingAgainstBaseURL: false) else {
            return ["requested": false, "error": "The Baton server has no music server address."]
        }
        components.queryItems = auth + [URLQueryItem(name: "v", value: "1.16.1"),
                                        URLQueryItem(name: "c", value: "baton-gateway"),
                                        URLQueryItem(name: "f", value: "json")]
        guard let url = components.url else { return ["requested": false, "error": "The scan address was not valid."] }
        do {
            let (data, status) = try await fetch(url)
            let envelope = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["subsonic-response"] as? [String: Any]
            if (200 ... 299).contains(status), envelope?["status"] as? String == "ok" {
                return ["requested": true]
            }
            let message = ((envelope?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
            return ["requested": false, "error": "The music server refused to scan: \(message)"]
        } catch {
            return ["requested": false, "error": "The music server didn't answer the scan request."]
        }
    }

    /// Subsonic's `t = md5(password + salt)`, lowercase hex.
    static func subsonicToken(password: String, salt: String) -> String {
        Insecure.MD5.hash(data: Data((password + salt).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static let randomSalt: @Sendable () -> String = {
        (0 ..< 8).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
    }

    public static let fetchWithURLSession: Fetch = { url in
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("baton-gateway", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // MARK: - Helpers

    private func displayPath(_ relative: String) -> String {
        "\(config.directory?.lastPathComponent ?? "")/\(relative)"
    }

    private func saveIndex() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(index) else { return }
        try? FileManager.default.createDirectory(at: indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: indexURL, options: .atomic)
    }

    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func head(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: 12)
    }

    private func disabled() -> Data {
        failure("404 Not Found", "disabled",
                "Adding music is off on this Baton server. Set BATON_IMPORT_DIRECTORY to turn it on.")
    }

    private func failure(_ status: String, _ code: String, _ message: String) -> Data {
        json(status, ["error": message, "code": code])
    }

    private func json(_ status: String, _ body: [String: Any]) -> Data {
        httpResponse(status: status, body: jsonObject(body))
    }
}
