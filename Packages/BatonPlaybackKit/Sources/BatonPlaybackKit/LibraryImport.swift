import AVFoundation
import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import Observation
import OSLog

private let importLog = Logger(subsystem: "io.tonebox.baton", category: "AddMusic")

// Add a track to the music library from a file or a link (`specs/add-music.md`).
//
// Navidrome has no upload command, so "add to my library" means: send the file to the user's own
// Baton server, which writes it into the folder Navidrome scans and asks for a scan, then wait
// until Navidrome lists it. "Keep on this device" is the other destination, always available.
// Everything here is shared by the Mac and the iPhone; the two apps only draw it.

// MARK: - What went wrong, in words

public enum LibraryImportProblem: LocalizedError, Equatable {
    case notALink
    case insecureLink
    case webPage
    case notAudioLink(String)
    case notAudio
    case cannotDecode
    case tooLarge(Int)
    case download(String)
    case unreadable(String)
    case noServer
    case serverTooOld
    case serverOff(String)
    case notWritable(String)
    case uploadRefused(String)
    case uploadFailed(String)
    case duplicateOnDevice(String)
    case cannotPlayHere(String)
    case differentMusicServer
    case noMusicServer

    public var errorDescription: String? {
        switch self {
        case .notALink:
            "That isn't a web address. Paste a link that starts with http:// or https://."
        case .insecureLink:
            "Baton only downloads https:// links. Download the file in your browser and add it from Files instead."
        case .webPage:
            "That link opens a web page, not an audio file. Baton only adds direct links to MP3, M4A, FLAC, Ogg, WAV or AIFF files."
        case let .notAudioLink(type):
            "That link isn't an audio file (it's \(type)). Baton only adds direct links to MP3, M4A, FLAC, Ogg, WAV or AIFF files."
        case .notAudio:
            "That file isn't audio Baton can add. It takes MP3, M4A, AAC, FLAC, Ogg, WAV and AIFF."
        case .cannotDecode:
            "That file looks like audio but can't be played. It may be damaged or only partly downloaded."
        case let .tooLarge(limit):
            "That file is larger than \(limit / 1_048_576) MB, the most Baton adds at once."
        case let .download(reason):
            "The link couldn't be downloaded: \(reason)"
        case let .unreadable(reason):
            "The file couldn't be read: \(reason)"
        case .noServer:
            "No Baton server is set up. Add one in Settings to put tracks in your library."
        case .serverTooOld:
            "Your Baton server is older than this app and can't add music. Update it to use Add to my library."
        case let .serverOff(reason):
            reason
        case let .notWritable(reason):
            reason
        case let .uploadRefused(reason):
            "Your Baton server didn't take the file: \(reason)"
        case let .uploadFailed(reason):
            "The file couldn't be sent to your Baton server: \(reason)"
        case let .duplicateOnDevice(title):
            "“\(title)” is already on this device."
        case .differentMusicServer:
            "Your Baton server adds music to a different music server than the one you're using."
        case .noMusicServer:
            "Connect to your music server in Settings to add tracks to your library."
        case let .cannotPlayHere(format):
            "This device can't play \(format) files itself. Add it to your library instead: your music server converts it as it plays."
        }
    }
}

// MARK: - The file under review

/// A file staged for adding: the copy this flow owns, what it is, and what its tags say.
public struct LibraryImportCandidate: Equatable, Sendable {
    public var fileURL: URL
    public var originalName: String
    public var format: LibraryImportContract.Format
    public var sizeBytes: Int
    /// Nil when AVFoundation cannot decode the format here (Ogg), which only rules out keeping it.
    public var durationSeconds: Double?
    public var sha256: String
    /// What the file's own tags say, nil where a tag is missing. Navidrome reads these, so they
    /// are also what the track is looked for by after the scan.
    public var tagTitle: String?
    public var tagArtist: String?
    public var tagAlbum: String?
    public var tagTrack: Int?

    public var playsOnThisDevice: Bool { durationSeconds != nil }

    /// Title, artist, album and track prefilled from the tags, or from the file name.
    public var suggested: (title: String, artist: String, album: String, track: Int?) {
        let fromName = LibraryImportContract.tags(fromFileName: originalName)
        return (tagTitle ?? fromName.title, tagArtist ?? fromName.artist ?? "", tagAlbum ?? "", tagTrack ?? fromName.track)
    }
}

public enum LibraryImportInspector {
    /// Read a staged file: its format from its first bytes, its size, its digest, whether it
    /// decodes, and its tags.
    public static func inspect(_ url: URL, originalName: String, limit: Int) async throws -> LibraryImportCandidate {
        let size: Int
        do {
            size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        } catch {
            throw LibraryImportProblem.unreadable(error.localizedDescription)
        }
        guard size <= limit else { throw LibraryImportProblem.tooLarge(limit) }
        guard size > 0, let head = try? readHead(url),
              let format = LibraryImportContract.sniff(head, extensionHint: (originalName as NSString).pathExtension)
        else { throw LibraryImportProblem.notAudio }
        let digest: String
        do { digest = try GatewayFiles.sha256(of: url) } catch { throw LibraryImportProblem.unreadable(error.localizedDescription) }

        let asset = AVURLAsset(url: url)
        var duration: Double?
        if let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
           let length = try? await asset.load(.duration), length.seconds.isFinite, length.seconds > 0 {
            duration = length.seconds
        }
        let isOgg = [.ogg, .oga, .opus].contains(format)
        if duration == nil, !isOgg { throw LibraryImportProblem.cannotDecode }

        var title: String?, artist: String?, album: String?, track: Int?
        if duration != nil {
            let common = (try? await asset.load(.commonMetadata)) ?? []
            title = await string(common, .commonIdentifierTitle)
            artist = await string(common, .commonIdentifierArtist)
            album = await string(common, .commonIdentifierAlbumName)
            track = await trackNumber(asset)
        }
        return LibraryImportCandidate(fileURL: url, originalName: originalName, format: format, sizeBytes: size,
                                      durationSeconds: duration, sha256: digest, tagTitle: title,
                                      tagArtist: artist, tagAlbum: album, tagTrack: track)
    }

    static func readHead(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 12) ?? Data()
    }

    private static func string(_ items: [AVMetadataItem], _ identifier: AVMetadataIdentifier) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first,
              let value = try? await item.load(.stringValue) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// ID3 `TRCK` ("3/12") or the iTunes `trkn` atom.
    private static func trackNumber(_ asset: AVURLAsset) async -> Int? {
        let all = (try? await asset.load(.metadata)) ?? []
        if let item = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: .id3MetadataTrackNumber).first,
           let text = try? await item.load(.stringValue),
           let number = Int(text.split(separator: "/").first.map(String.init) ?? "") {
            return number
        }
        if let item = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: .iTunesMetadataTrackNumber).first,
           let data = try? await item.load(.dataValue), data.count >= 4 {
            let number = Int(data[data.startIndex + 2]) << 8 | Int(data[data.startIndex + 3])
            return number > 0 ? number : nil
        }
        return nil
    }
}

// MARK: - Fetching a link

/// A direct link to an audio file, fetched to disk with a size cap, its `Content-Type` checked
/// as it answers. Never a page: `text/html` is refused before a byte of body is kept, and nothing
/// is ever extracted from one.
public enum LibraryImportDownload {
    /// Protocol classes in front of the session's own, for tests. Empty in production.
    nonisolated(unsafe) public static var testProtocolClasses: [AnyClass] = []

    public static func isLink(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Download `url` into `folder`, answering the file and the name it should be known by.
    public static func fetch(_ url: URL, limit: Int, into folder: URL,
                             progress: @escaping @Sendable (Double?) -> Void = { _ in }) async throws -> (file: URL, name: String) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appendingPathComponent("download-\(UUID().uuidString)")
        let collector = Collector(file: partial, limit: limit, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        if !testProtocolClasses.isEmpty {
            configuration.protocolClasses = testProtocolClasses + (configuration.protocolClasses ?? [])
        }
        let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("Baton", forHTTPHeaderField: "User-Agent")
        let task = session.dataTask(with: request)
        let response: HTTPURLResponse
        do {
            response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    collector.begin(continuation)
                    task.resume()
                }
            } onCancel: { task.cancel() }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        // The bytes decide, whatever the server called them.
        let head = (try? LibraryImportInspector.readHead(partial)) ?? Data()
        let suggested = response.suggestedFilename ?? url.lastPathComponent
        guard let format = LibraryImportContract.sniff(head, extensionHint: (suggested as NSString).pathExtension) else {
            try? FileManager.default.removeItem(at: partial)
            if LibraryImportContract.isWebPageContentType(response.value(forHTTPHeaderField: "Content-Type")) {
                throw LibraryImportProblem.webPage
            }
            throw LibraryImportProblem.notAudio
        }
        var name = suggested.isEmpty ? "Download" : suggested
        if LibraryImportContract.Format(fileExtension: (name as NSString).pathExtension) == nil {
            name += ".\(format.rawValue)"
        }
        let named = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-"))
        try? FileManager.default.removeItem(at: named)
        try FileManager.default.moveItem(at: partial, to: named)
        return (named, name)
    }

    final class Collector: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let file: URL
        private let limit: Int
        private let progress: @Sendable (Double?) -> Void
        private var handle: FileHandle?
        private var received = 0
        private var expected: Int64 = -1
        private var response: HTTPURLResponse?
        private var problem: Error?
        private var continuation: CheckedContinuation<HTTPURLResponse, Error>?

        init(file: URL, limit: Int, progress: @escaping @Sendable (Double?) -> Void) {
            self.file = file
            self.limit = limit
            self.progress = progress
        }

        func begin(_ continuation: CheckedContinuation<HTTPURLResponse, Error>) {
            lock.withLock { self.continuation = continuation }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let refusal: Error? = {
                guard let http = response as? HTTPURLResponse else { return LibraryImportProblem.download("no answer") }
                guard (200 ... 299).contains(http.statusCode) else {
                    return LibraryImportProblem.download("the address answered with HTTP \(http.statusCode).")
                }
                let type = http.value(forHTTPHeaderField: "Content-Type")
                if LibraryImportContract.isWebPageContentType(type) { return LibraryImportProblem.webPage }
                guard LibraryImportContract.isAcceptedContentType(type) else {
                    return LibraryImportProblem.notAudioLink(type?.split(separator: ";").first.map(String.init) ?? "unknown")
                }
                if http.expectedContentLength > Int64(limit) { return LibraryImportProblem.tooLarge(limit) }
                return nil
            }()
            lock.withLock {
                self.response = response as? HTTPURLResponse
                self.expected = response.expectedContentLength
                if let refusal { problem = refusal } else {
                    FileManager.default.createFile(atPath: file.path, contents: nil)
                    handle = try? FileHandle(forWritingTo: file)
                }
            }
            completionHandler(refusal == nil ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var fraction: Double?
            var over = false
            lock.withLock {
                received += data.count
                if received > limit {
                    problem = LibraryImportProblem.tooLarge(limit)
                    over = true
                } else {
                    try? handle?.write(contentsOf: data)
                    if expected > 0 { fraction = min(1, Double(received) / Double(expected)) }
                }
            }
            if over { dataTask.cancel() } else { progress(fraction) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, problem, response) = lock.withLock { () -> (CheckedContinuation<HTTPURLResponse, Error>?, Error?, HTTPURLResponse?) in
                try? handle?.close()
                handle = nil
                defer { self.continuation = nil }
                return (self.continuation, self.problem, self.response)
            }
            if let problem { continuation?.resume(throwing: problem); return }
            if let error { continuation?.resume(throwing: LibraryImportProblem.download(error.localizedDescription)); return }
            guard let response else { continuation?.resume(throwing: LibraryImportProblem.download("no answer")); return }
            continuation?.resume(returning: response)
        }
    }
}

// MARK: - The Baton server

public struct LibraryImportServerStatus: Equatable, Sendable {
    public var enabled: Bool
    public var writable: Bool
    public var folder: String?
    public var maximumBytes: Int
    public var reason: String?
    /// The origin of the music server the Baton server writes into (`LibraryImportContract.origin`).
    public var musicServer: String?

    public init(enabled: Bool, writable: Bool, folder: String?, maximumBytes: Int, reason: String?,
                musicServer: String? = nil) {
        self.enabled = enabled
        self.writable = writable
        self.folder = folder
        self.maximumBytes = maximumBytes
        self.reason = reason
        self.musicServer = musicServer
    }
}

public struct LibraryImportUploadResult: Equatable, Sendable {
    public var duplicate: Bool
    /// `Baton Uploads/Artist/Album/01 Title.flac`.
    public var path: String
    public var scanRequested: Bool
    public var scanError: String?

    public init(duplicate: Bool, path: String, scanRequested: Bool, scanError: String?) {
        self.duplicate = duplicate
        self.path = path
        self.scanRequested = scanRequested
        self.scanError = scanError
    }
}

/// What the flow needs of the Baton server. `GatewayLibraryImport` is the real one.
public protocol LibraryImportServer: Sendable {
    func status() async throws -> LibraryImportServerStatus
    /// The library path of these bytes when the server added them before, else nil.
    func lookup(sha256: String) async throws -> String?
    func upload(_ candidate: LibraryImportCandidate, title: String, artist: String, album: String, track: Int?,
                progress: @escaping @Sendable (Double) -> Void) async throws -> LibraryImportUploadResult
}

public struct GatewayLibraryImport: LibraryImportServer {
    let gatewayURL: URL
    let token: String
    let session: URLSession

    public init(gatewayURL: URL, token: String, session: URLSession = .shared) {
        self.gatewayURL = gatewayURL
        self.token = token
        self.session = session
    }

    private func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: GatewayAddress.root(gatewayURL).appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func json(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func status() async throws -> LibraryImportServerStatus {
        let (data, response) = try await session.data(for: request("GET", "v1/library/import"))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw LibraryImportProblem.serverTooOld }
        guard (200 ... 299).contains(status) else {
            throw LibraryImportProblem.uploadRefused((Self.json(data)["error"] as? String) ?? "HTTP \(status)")
        }
        let body = Self.json(data)
        return LibraryImportServerStatus(enabled: body["enabled"] as? Bool ?? false,
                                         writable: body["writable"] as? Bool ?? false,
                                         folder: body["folder"] as? String,
                                         maximumBytes: body["maxBytes"] as? Int ?? LibraryImportContract.defaultMaximumBytes,
                                         reason: body["reason"] as? String,
                                         musicServer: body["musicServer"] as? String)
    }

    public func lookup(sha256: String) async throws -> String? {
        let (data, response) = try await session.data(for: request("GET", "v1/library/import/\(sha256)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return Self.json(data)["path"] as? String
    }

    public func upload(_ candidate: LibraryImportCandidate, title: String, artist: String, album: String, track: Int?,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> LibraryImportUploadResult {
        typealias C = LibraryImportContract
        var request = request("PUT", "v1/library/import")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(candidate.sha256, forHTTPHeaderField: C.digestHeader)
        request.setValue(candidate.format.rawValue, forHTTPHeaderField: C.formatHeader)
        request.setValue(C.headerEncode(title), forHTTPHeaderField: C.titleHeader)
        if !artist.isEmpty { request.setValue(C.headerEncode(artist), forHTTPHeaderField: C.artistHeader) }
        if !album.isEmpty { request.setValue(C.headerEncode(album), forHTTPHeaderField: C.albumHeader) }
        if let track { request.setValue(String(track), forHTTPHeaderField: C.trackHeader) }
        request.timeoutInterval = 600
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: request, fromFile: candidate.fileURL,
                                                        delegate: UploadProgress(progress))
        } catch {
            throw LibraryImportProblem.uploadFailed(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = Self.json(data)
        let message = body["error"] as? String ?? "HTTP \(status)"
        switch status {
        case 200, 201:
            let scan = body["scan"] as? [String: Any]
            return LibraryImportUploadResult(duplicate: body["status"] as? String == "duplicate",
                                             path: body["path"] as? String ?? "",
                                             scanRequested: scan?["requested"] as? Bool ?? false,
                                             scanError: scan?["error"] as? String)
        case 404 where body["code"] as? String == "disabled": throw LibraryImportProblem.serverOff(message)
        case 404: throw LibraryImportProblem.serverTooOld
        case 500 where body["code"] as? String == "notWritable": throw LibraryImportProblem.notWritable(message)
        default: throw LibraryImportProblem.uploadRefused(message)
        }
    }

    final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard totalBytesExpectedToSend > 0 else { return }
            report(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        }
    }
}

// MARK: - The music server, after the scan

/// What the flow needs of the music server the app plays from: whether it is scanning, a search,
/// and which server it is, to compare with the one the Baton server writes into. No sign-in ever
/// leaves the app for the Baton server (review of an internal task).
public protocol LibraryImportLibrary: Sendable {
    func scanStatus() async throws -> NavidromeScanStatus
    func searchSongs(_ query: String) async throws -> [NavidromeSong]
    var serverOrigin: String? { get }
}

extension NavidromeClient: LibraryImportLibrary {
    public func scanStatus() async throws -> NavidromeScanStatus { try await getScanStatus() }
    public func searchSongs(_ query: String) async throws -> [NavidromeSong] {
        try await search3(query: query, songCount: 50, albumCount: 0, artistCount: 0).songs
    }
    public var serverOrigin: String? { LibraryImportContract.origin(of: credentials.baseURL) }
}

public enum LibraryImportMatch {
    /// The scanned song that is the file just added, or nil. The title must match one of the
    /// names it could have (the edited title, the file's own tag, the file name Navidrome falls
    /// back to); then artist, album and length must agree well enough to rule out a namesake.
    ///
    /// `excluding` are the songs the same search found before the upload: a same-named track that
    /// was already in the library is never taken for the new one. When both lengths are known
    /// they must agree to within `lengthTolerance` seconds.
    public static let lengthTolerance: Double = 3

    public static func best(in songs: [NavidromeSong], titles: [String], artists: [String], albums: [String],
                            durationSeconds: Double?, excluding: Set<String> = []) -> NavidromeSong? {
        let titleKeys = Set(titles.map(LibraryImportContract.matchKey).filter { !$0.isEmpty })
        let artistKeys = Set(artists.map(LibraryImportContract.matchKey).filter { !$0.isEmpty })
        let albumKeys = Set(albums.map(LibraryImportContract.matchKey).filter { !$0.isEmpty })
        var best: (song: NavidromeSong, score: Int)?
        for song in songs where !excluding.contains(song.id) && titleKeys.contains(LibraryImportContract.matchKey(song.title)) {
            var score = 0
            if let durationSeconds, let length = song.duration {
                guard abs(Double(length) - durationSeconds) <= lengthTolerance else { continue }
                score += 1
            }
            if artistKeys.contains(LibraryImportContract.matchKey(song.artist)) { score += 2 }
            if albumKeys.contains(LibraryImportContract.matchKey(song.album)) { score += 2 }
            // A title alone is a namesake; title and length, or title and artist or album, is the file.
            guard score >= 1 else { continue }
            if best == nil || score > best!.score { best = (song, score) }
        }
        return best?.song
    }
}

// MARK: - The flow both apps draw

@MainActor
@Observable
public final class LibraryImportFlow {

    public enum Destination: String, Sendable { case library, device }

    public enum Phase: Equatable, Sendable {
        case checking
        case uploading(Double)
        case scanning
        case finding
        case keeping
    }

    public enum Outcome: Equatable, Sendable {
        /// Listed by the music server: ready to play.
        case inLibrary(NavidromeSong, path: String)
        /// Written to the music folder but not listed yet; the message says why.
        case savedNotListed(path: String, message: String)
        case onDevice(AddedMusicStore.Item)
    }

    public enum Step: Equatable, Sendable {
        case source
        case fetching(Double?)
        case inspecting
        case review
        case working(Phase)
        case done(Outcome)
        case failed(String)
    }

    public enum ServerAvailability: Equatable, Sendable {
        case unknown
        case checking
        case available(LibraryImportServerStatus)
        case unavailable(String)

        public var isAvailable: Bool { if case .available = self { return true } else { return false } }
        public var reason: String? { if case let .unavailable(reason) = self { return reason } else { return nil } }
    }

    public struct Timing: Sendable {
        public var pollInterval: Duration
        public var scanTimeout: Duration
        public var findAttempts: Int

        public init(pollInterval: Duration = .seconds(2), scanTimeout: Duration = .seconds(180), findAttempts: Int = 8) {
            self.pollInterval = pollInterval
            self.scanTimeout = scanTimeout
            self.findAttempts = findAttempts
        }
    }

    public private(set) var step: Step = .source
    public private(set) var candidate: LibraryImportCandidate?
    public private(set) var server: ServerAvailability = .unknown
    public var title = ""
    public var artist = ""
    public var album = ""
    public var track: Int?
    public var destination: Destination = .device

    private let store: AddedMusicStore
    private let makeServer: @MainActor () -> LibraryImportServer?
    private let makeLibrary: @MainActor () -> LibraryImportLibrary?
    private let timing: Timing
    private let workFolder: URL

    public init(store: AddedMusicStore,
                server: @escaping @MainActor () -> LibraryImportServer?,
                library: @escaping @MainActor () -> LibraryImportLibrary?,
                timing: Timing = Timing()) {
        self.store = store
        self.makeServer = server
        self.makeLibrary = library
        self.timing = timing
        workFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("AddMusic", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    // No deinit clean-up: a main-actor class's deinit cannot reach its state. `reset` and
    // `discard` tidy, and the folder is under the temporary directory the system empties.

    /// The cap in force: the server's when it says one, else the contract's default.
    public var limit: Int {
        if case let .available(status) = server { return status.maximumBytes }
        return LibraryImportContract.defaultMaximumBytes
    }

    /// Where the server will file it, for the review screen.
    public var plannedLibraryPath: String? {
        guard let candidate, case let .available(status) = server else { return nil }
        let parts = LibraryImportContract.relativePath(artist: artist, album: album, title: title, track: track,
                                                       format: candidate.format)
        return ([status.folder ?? ""] + parts).joined(separator: "/")
    }

    /// Why "Keep on this device" cannot be chosen, or nil when it can.
    public var deviceUnavailableReason: String? {
        guard let candidate else { return nil }
        if !candidate.playsOnThisDevice { return LibraryImportProblem.cannotPlayHere(candidate.format.displayName).errorDescription }
        if let existing = store.item(sha256: candidate.sha256) {
            return LibraryImportProblem.duplicateOnDevice(existing.track.title).errorDescription
        }
        return nil
    }

    /// Ask the Baton server whether it adds music. Called when the sheet opens.
    public func refreshServer() async {
        guard let server = makeServer() else {
            self.server = .unavailable(LibraryImportProblem.noServer.errorDescription ?? "")
            return
        }
        self.server = .checking
        do {
            let status = try await server.status()
            if !status.enabled {
                self.server = .unavailable(status.reason ?? "Your Baton server isn't set up to add music. Set BATON_IMPORT_DIRECTORY on it, or keep the track on this device.")
            } else if !status.writable {
                self.server = .unavailable(status.reason ?? "Your Baton server can't write to its import folder.")
            } else if let library = makeLibrary(), let origin = library.serverOrigin {
                // Only into the music server this app plays from: otherwise the track lands in a
                // library the app cannot see, and the search after the scan asks the wrong server.
                self.server = origin == status.musicServer ? .available(status)
                    : .unavailable(LibraryImportProblem.differentMusicServer.errorDescription ?? "")
            } else {
                self.server = .unavailable(LibraryImportProblem.noMusicServer.errorDescription ?? "")
            }
        } catch let problem as LibraryImportProblem {
            self.server = .unavailable(problem.errorDescription ?? "")
        } catch {
            self.server = .unavailable("Your Baton server didn't answer: \(error.localizedDescription)")
        }
        if candidate != nil { chooseDefaultDestination() }
    }

    /// A file from the picker, a drop, Files or the share sheet. Copied first: a picked file is
    /// ours to read only for a moment, and the copy is what is hashed, sent and kept.
    public func open(file url: URL) async {
        step = .inspecting
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = workFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard size <= limit else { throw LibraryImportProblem.tooLarge(limit) }
            try FileManager.default.copyItem(at: url, to: copy)
        } catch let problem as LibraryImportProblem {
            fail(problem); return
        } catch {
            fail(.unreadable(error.localizedDescription)); return
        }
        await inspect(copy, name: url.lastPathComponent)
    }

    /// A pasted or typed link.
    public func open(link text: String) async {
        guard let url = LibraryImportDownload.isLink(text) else { fail(.notALink); return }
        // Refused here in words, rather than as the system's raw App Transport Security error.
        guard url.scheme?.lowercased() == "https" else { fail(.insecureLink); return }
        step = .fetching(nil)
        do {
            let fetched = try await LibraryImportDownload.fetch(
                url, limit: limit, into: workFolder.appendingPathComponent(UUID().uuidString, isDirectory: true),
                progress: { [weak self] fraction in Task { @MainActor in self?.fetchProgress(fraction) } })
            await inspect(fetched.file, name: fetched.name)
        } catch let problem as LibraryImportProblem {
            fail(problem)
        } catch {
            fail(.download(error.localizedDescription))
        }
    }

    private func fetchProgress(_ fraction: Double?) {
        if case .fetching = step { step = .fetching(fraction) }
    }

    private func inspect(_ file: URL, name: String) async {
        step = .inspecting
        do {
            let found = try await LibraryImportInspector.inspect(file, originalName: name, limit: limit)
            candidate = found
            let suggested = found.suggested
            title = suggested.title
            artist = suggested.artist
            album = suggested.album
            track = suggested.track
            chooseDefaultDestination()
            step = .review
        } catch let problem as LibraryImportProblem {
            fail(problem)
        } catch {
            fail(.unreadable(error.localizedDescription))
        }
    }

    private func chooseDefaultDestination() {
        if server.isAvailable { destination = .library } else if deviceUnavailableReason == nil { destination = .device }
    }

    /// Whether the chosen destination can go ahead.
    public var canStart: Bool {
        guard candidate != nil, step == .review,
              !title.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch destination {
        case .library: return server.isAvailable
        case .device: return deviceUnavailableReason == nil
        }
    }

    public func start() async {
        guard canStart, let candidate else { return }
        let title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = self.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = self.album.trimmingCharacters(in: .whitespacesAndNewlines)
        switch destination {
        case .device: keep(candidate, title: title, artist: artist, album: album)
        case .library: await addToLibrary(candidate, title: title, artist: artist, album: album)
        }
    }

    private func keep(_ candidate: LibraryImportCandidate, title: String, artist: String, album: String) {
        step = .working(.keeping)
        do {
            let item = try store.add(copying: candidate.fileURL, title: title, artist: artist, album: album, track: track,
                                     durationSeconds: candidate.durationSeconds, sha256: candidate.sha256,
                                     format: candidate.format, originalName: candidate.originalName)
            step = .done(.onDevice(item))
            discardWork()
        } catch let error as AddedMusicStore.StoreError {
            if case let .duplicate(existing) = error { fail(.duplicateOnDevice(existing)) } else {
                step = .failed(error.errorDescription ?? "The track could not be kept.")
            }
        } catch {
            step = .failed(error.localizedDescription)
        }
    }

    private func addToLibrary(_ candidate: LibraryImportCandidate, title: String, artist: String, album: String) async {
        guard let server = makeServer() else { fail(.noServer); return }
        guard let library = makeLibrary() else { fail(.noMusicServer); return }
        step = .working(.checking)
        // Every name the new track could be listed under: the edited title, the file's own tag
        // (which Navidrome reads first) and the file name the server will write (its fallback).
        let plannedStem = (LibraryImportContract.relativePath(artist: artist, album: album, title: title, track: track,
                                                              format: candidate.format).last.map { ($0 as NSString).deletingPathExtension })
        var titles = [title, candidate.tagTitle, plannedStem, plannedStem.map { LibraryImportContract.tags(fromFileName: $0).title }]
            .compactMap { $0 }
        let artists = [artist, candidate.tagArtist].compactMap { $0 }
        let albums = [album, candidate.tagAlbum].compactMap { $0 }
        let path: String
        var scanRequested = true
        var scanError: String?
        // Songs already listed under those names before anything is sent: never the new track.
        var existing = Set<String>()
        do {
            if let known = try? await server.lookup(sha256: candidate.sha256) {
                // Already sent once and still there: find it rather than send it again.
                path = known
                scanRequested = false
            } else {
                existing = Set(await search(library, titles).map(\.id))
                guard !Task.isCancelled else { return }
                step = .working(.uploading(0))
                let result = try await server.upload(
                    candidate, title: title, artist: artist, album: album, track: track,
                    progress: { [weak self] fraction in Task { @MainActor in self?.uploadProgress(fraction) } })
                path = result.path
                scanRequested = result.scanRequested && !result.duplicate
                scanError = result.scanError
            }
        } catch {
            // A sheet closed mid-upload leaves nothing to report and nothing more to do.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            if let problem = error as? LibraryImportProblem { fail(problem) } else { fail(.uploadFailed(error.localizedDescription)) }
            return
        }
        guard !Task.isCancelled else { return }
        importLog.notice("added a track to the music folder")
        let written = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        titles += [written, LibraryImportContract.tags(fromFileName: written).title]
        if scanRequested {
            step = .working(.scanning)
            await waitForScan(library)
        }
        step = .working(.finding)
        for attempt in 0 ..< max(1, timing.findAttempts) {
            guard !Task.isCancelled else { return }
            if attempt > 0 { try? await Task.sleep(for: timing.pollInterval) }
            let songs = await search(library, titles)
            if let song = LibraryImportMatch.best(in: songs, titles: titles, artists: artists, albums: albums,
                                                  durationSeconds: candidate.durationSeconds, excluding: existing) {
                step = .done(.inLibrary(song, path: path))
                discardWork()
                return
            }
        }
        guard !Task.isCancelled else { return }
        let message: String
        if let scanError {
            message = "Saved to your music folder, but \(scanError.prefix(1).lowercased() + scanError.dropFirst()) It will appear after the music server's next scan."
        } else {
            message = "Saved to your music folder, but your music server hasn't listed it yet. It should appear after its next scan."
        }
        step = .done(.savedNotListed(path: path, message: message))
        discardWork()
    }

    /// One search per distinct name.
    private func search(_ library: LibraryImportLibrary, _ titles: [String]) async -> [NavidromeSong] {
        var songs: [NavidromeSong] = []
        var asked = Set<String>()
        for query in titles where !query.isEmpty && asked.insert(LibraryImportContract.matchKey(query)).inserted {
            guard !Task.isCancelled else { break }
            songs += (try? await library.searchSongs(query)) ?? []
        }
        return songs
    }

    private func uploadProgress(_ fraction: Double) {
        if case .working(.uploading) = step { step = .working(.uploading(fraction)) }
    }

    /// Until the music server says it is no longer scanning, or the time runs out. A scan that
    /// had already finished before the first look reads as not scanning, which is fine: the
    /// search after it is what decides.
    private func waitForScan(_ library: LibraryImportLibrary) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timing.scanTimeout)
        try? await Task.sleep(for: timing.pollInterval)
        while clock.now < deadline, !Task.isCancelled {
            guard let status = try? await library.scanStatus() else { return }
            if !status.scanning { return }
            try? await Task.sleep(for: timing.pollInterval)
        }
    }

    private func fail(_ problem: LibraryImportProblem) {
        step = .failed(problem.errorDescription ?? "Something went wrong.")
    }

    /// Back to the source step for another file.
    public func reset() {
        discardWork()
        candidate = nil
        title = ""
        artist = ""
        album = ""
        track = nil
        step = .source
    }

    /// Back to the review step after a failure that left the file in hand.
    public func backToReview() {
        if candidate != nil { step = .review } else { step = .source }
    }

    /// The staged copies, once nothing needs them.
    public func discardWork() {
        try? FileManager.default.removeItem(at: workFolder)
    }

    // MARK: - Formatting for the review screen

    public static func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    public static func durationText(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "Unknown length" }
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
