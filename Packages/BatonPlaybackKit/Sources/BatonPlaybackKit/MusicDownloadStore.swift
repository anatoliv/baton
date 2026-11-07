import CryptoKit
import Foundation
import Observation
import OSLog
import BatonSubsonicKit
import BatonSubsonicModels

private let downloadLog = Logger(subsystem: "io.tonebox.baton", category: "MusicDownloads")

/// Offline downloads for music. Fetches a track's stream to a user-chosen folder (an
/// Application Support cache by default) and serves it from disk on later plays — the
/// streaming path just prefers a local file via `localURL(for:)`.
///
/// Filenames follow a user template (`{artist} - {title}` by default) so downloads are
/// human-readable. Because the player looks tracks up by **id**, a small on-disk manifest
/// (`.tonebox-downloads.json`) maps each song id to its file. Legacy downloads named
/// `<id>.mp3` still resolve via a fallback, so switching to templated names is safe.
@MainActor
@Observable
public final class MusicDownloadStore {
    public static let shared = MusicDownloadStore()

    /// Song ids with a completed local download.
    public private(set) var downloadedIDs: Set<String> = []
    /// Song ids currently downloading.
    public private(set) var inFlight: Set<String> = []
    /// Songs whose most recent download attempt failed, keyed by id — retained (not just the id) so
    /// the Downloads screen can offer a working Retry without re-resolving the track. Surfaced so a
    /// partly-failed batch is visible (not just logged) instead of the spinner vanishing with the
    /// user none the wiser. Cleared per id on a successful (re)download.
    public private(set) var failedDownloads: [String: NavidromeSong] = [:]
    /// Ids of failed downloads (compat shim over `failedDownloads`).
    public var failedIDs: Set<String> { Set(failedDownloads.keys) }
    /// Live download progress per in-flight song id (0…1), so the Downloads screen can show a real
    /// progress bar instead of an opaque spinner. Absent once a download finishes.
    public private(set) var downloadProgress: [String: Double] = [:]
    /// albumID → count of that album's downloaded tracks. Observable, so an album row's
    /// download badge (full vs partial) updates as tracks are cached/removed. Albums have a
    /// natural per-song key (`albumID`) and a track total (`songCount`), so this alone gives
    /// accurate full/partial even for ad-hoc single-track downloads.
    public private(set) var downloadedAlbumCounts: [String: Int] = [:]
    /// collection key (`artist:<id>` / `playlist:<id>`) → the member track ids captured when
    /// that collection was downloaded as a unit. Artists and playlists have no cheap per-song
    /// key or track total, so their badge is computed from this recorded membership intersected
    /// with `downloadedIDs` — accurate complete/partial, no name-matching. Observable.
    public private(set) var downloadedCollections: [String: Set<String>] = [:]

    @ObservationIgnored public static let folderKey = "tonebox.music.downloadFolder"
    @ObservationIgnored public static let templateKey = "tonebox.music.downloadFilenameTemplate"
    /// Default filename template. Tokens: `{artist} {album} {title} {id}`.
    public static let defaultTemplate = "{artist} - {title}"
    public static let manifestName = ".tonebox-downloads.json"
    /// Sidecar manifest of lightweight track metadata, so the Downloads screen can show
    /// real titles/artists and re-play a track offline without touching the server.
    public static let metaName = ".tonebox-downloads-meta.json"
    /// Sidecar recording each downloaded collection's member track ids (artist / playlist),
    /// so their download badge reports accurate complete/partial state.
    public static let collectionsName = ".tonebox-downloads-collections.json"

    /// Where downloads are written + read. Observable so Settings reflects a change.
    public private(set) var directory: URL
    /// songID → filename (relative to `directory`). Persisted alongside the files.
    @ObservationIgnored private var manifest: [String: String] = [:]
    /// songID → cached track metadata (title / artist / album / duration), written on
    /// download. Legacy downloads with no entry fall back to the parsed filename.
    @ObservationIgnored private var meta: [String: DownloadMeta] = [:]
    /// URLSession used for downloads. Injectable so tests can stub HTTP responses
    /// Defaults to `.shared`.
    @ObservationIgnored public var urlSession: URLSession = .shared
    /// Supplies each song id's last-played time for LRU storage-cap eviction. Wired by MusicModel
    /// from play history; nil ⇒ never-played ordering (cap still enforced by size).
    @ObservationIgnored public var lastPlayedProvider: (() -> [String: Date])?
    /// Bumped by every `deleteAll` and carried by each background task, so a task from before
    /// a purge that still finishes (its completion already queued, or replayed after a
    /// relaunch) is dropped rather than writing the old account back, even into a later
    /// download of the same song. Persisted, because the session outlives the process.
    @ObservationIgnored public static let purgeGenerationKey = "baton.downloads.purgeGeneration"
    var purgeGeneration: Int { defaults.integer(forKey: Self.purgeGenerationKey) }

    /// A downloaded track, resolved for display + playback by `downloadedItems()`.
    public struct DownloadItem: Identifiable, Hashable {
        public let id: String
        /// Absolute on-disk location of the audio file.
        public let url: URL
        /// File size in bytes.
        public let byteSize: Int64
        /// Best-effort display title (cached metadata, else parsed from the filename).
        public let title: String
        public let artist: String?
        public let album: String?
        public let duration: Int?
        /// Cover-art id (for the Downloads thumbnail). Nil for legacy downloads saved before
        /// the id was persisted, or externally-added files.
        public let coverArtID: String?
        /// Direct artwork URL — set for downloaded podcast episodes (which have no coverArtID).
        public let artworkURL: URL?

        /// A `NavidromeSong` good enough to hand to the player — the controller resolves
        /// the local file for playback, so no server round-trip is needed. Falls back to the
        /// song id for cover art (Navidrome's getCoverArt accepts it) so the now-playing bar
        /// shows artwork even for downloads saved before the cover id was persisted. A podcast
        /// download carries its direct `artworkURL`, which every now-playing surface prefers.
        public var song: NavidromeSong {
            var song = NavidromeSong(
                id: id, title: title, artist: artist, album: album,
                duration: duration, coverArtID: coverArtID ?? (artworkURL == nil ? id : nil)
            )
            song.artworkURL = artworkURL
            return song
        }
    }

    /// Persisted metadata sidecar entry.
    private struct DownloadMeta: Codable {
        var title: String
        var artist: String?
        var album: String?
        var albumID: String?
        var duration: Int?
        var coverArtID: String?
        var artworkURL: URL?
        /// The file this download was written to, recorded a second time here so the id-to-file
        /// mapping survives the loss of the manifest. Optional because downloads saved before
        /// this field existed have no value for it, and those fall back to matching by name.
        var file: String?
    }

    // MARK: - Collection download state

    /// How many of an album's tracks are downloaded (for the full/partial badge).
    public func downloadedCount(albumID: String) -> Int { downloadedAlbumCounts[albumID] ?? 0 }

    public static func collectionKey(kind: String, id: String) -> String { "\(kind):\(id)" }

    /// Records a downloaded collection's full member set — called when an artist/playlist is
    /// downloaded as a unit — so its badge reports accurate complete/partial state.
    public func registerCollection(kind: String, id: String, trackIDs: [String]) {
        guard !id.isEmpty, !trackIDs.isEmpty else { return }
        downloadedCollections[Self.collectionKey(kind: kind, id: id)] = Set(trackIDs)
        saveCollections()
    }

    /// `(downloaded, total)` member counts for a recorded collection, or nil if it was never
    /// downloaded as a unit (so its badge stays hidden).
    public func collectionMemberCount(kind: String, id: String) -> (downloaded: Int, total: Int)? {
        guard let members = downloadedCollections[Self.collectionKey(kind: kind, id: id)], !members.isEmpty else { return nil }
        let downloaded = members.reduce(0) { $0 + (downloadedIDs.contains($1) ? 1 : 0) }
        return (downloaded, members.count)
    }

    /// Adds `delta` (±1) to the per-album downloaded-track count for one track's metadata,
    /// dropping keys that reach zero so `downloadedCount(albumID:)` stays honest.
    private func adjustAggregates(_ meta: DownloadMeta?, delta: Int) {
        guard let meta, let albumID = meta.albumID, !albumID.isEmpty else { return }
        let next = (downloadedAlbumCounts[albumID] ?? 0) + delta
        if next > 0 { downloadedAlbumCounts[albumID] = next } else { downloadedAlbumCounts[albumID] = nil }
    }

    public static func defaultDirectory() -> URL {
        // The one Baton directory that is not under `Application Support/Baton` — the cache is
        // shared with Tonebox and predates the split. A probe launch still gets its own, so a
        // throwaway device cannot write into the owner's downloaded music.
        if BatonStorage.isProbe { return BatonStorage.supportSubdirectory("music-cache") }
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Tonebox/music-cache", isDirectory: true)
    }

    public var isUsingCustomFolder: Bool {
        defaults.string(forKey: Self.folderKey) != nil
    }

    /// The filename template (persisted). Only affects **future** downloads.
    public var filenameTemplate: String {
        get { defaults.string(forKey: Self.templateKey) ?? Self.defaultTemplate }
        set { defaults.set(newValue, forKey: Self.templateKey) }
    }

    /// Whether downloaded audio is kept out of backups: true on the iPhone, false on the Mac
    /// (`BackupExclusion`, DOC-24). The manifest, metadata and collections files are never
    /// excluded, because they are what names the files.
    @ObservationIgnored private let excludesAudioFromBackup: Bool

    /// Where this store's settings persist: `BatonStorage.defaults` in the app. A test passes a
    /// throwaway suite, because in the app-hosted Mac tests that default is the owner's real
    /// `io.tonebox.baton` domain, and a test folder written there replaces theirs (2026-10-22).
    @ObservationIgnored private let defaults: UserDefaults

    public init(excludesAudioFromBackup: Bool = BackupExclusion.appliesOnThisPlatform,
                defaults: UserDefaults = BatonStorage.defaults) {
        self.excludesAudioFromBackup = excludesAudioFromBackup
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.folderKey)
        directory = stored.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultDirectory()
        ensureDirectoryAndRescan()
    }

    /// Point downloads at `url` (persisted). Existing downloads elsewhere aren't moved;
    /// the "downloaded" set is re-scanned from the new folder + its manifest.
    public func setDownloadFolder(_ url: URL) {
        directory = url
        defaults.set(url.path, forKey: Self.folderKey)
        ensureDirectoryAndRescan()
    }

    /// Revert to the default Application Support cache.
    public func resetDownloadFolder() {
        defaults.removeObject(forKey: Self.folderKey)
        directory = Self.defaultDirectory()
        ensureDirectoryAndRescan()
    }

    // MARK: - Filename templating

    /// Render the template for a song into a safe, de-duplicated `<name>.<ext>`.
    public func filename(for song: NavidromeSong, ext: String = "mp3") -> String {
        var taken = manifest
        let plain = Self.renderFilename(
            template: filenameTemplate,
            artist: song.artist, album: song.album, title: song.title, id: song.id,
            taken: [:], ext: ext
        )
        // A file already there under that name that is not this song's download is the user's
        // own (the folder can be their library), so it counts as taken by another owner.
        if manifest[song.id]?.caseInsensitiveCompare(plain) != .orderedSame,
           FileManager.default.fileExists(atPath: directory.appendingPathComponent(plain).path) {
            taken[""] = plain
        }
        return Self.renderFilename(
            template: filenameTemplate,
            artist: song.artist, album: song.album, title: song.title, id: song.id,
            taken: taken, ext: ext
        )
    }

    /// Map a response Content-Type to a file extension so a downloaded original is named
    /// honestly (a FLAC as .flac, an AAC podcast as .m4a — not a lying .mp3).
    public static func fileExtension(forContentType type: String?) -> String {
        switch (type ?? "").lowercased() {
        case let t where t.contains("flac"): return "flac"
        case let t where t.contains("mp4") || t.contains("m4a") || t.contains("aac"): return "m4a"
        case let t where t.contains("ogg") || t.contains("opus"): return "ogg"
        case let t where t.contains("wav"): return "wav"
        default: return "mp3"
        }
    }

    /// Pure filename renderer (unit-tested). Substitutes the tokens, sanitizes the
    /// result, and disambiguates with a short id suffix if a **different** song already
    /// owns the same name.
    public nonisolated static func renderFilename(
        template: String,
        artist: String?, album: String?, title: String, id: String,
        taken: [String: String], ext: String = "mp3"
    ) -> String {
        let tokens: [(String, String)] = [
            ("{artist}", (artist ?? "").trimmingCharacters(in: .whitespaces)),
            ("{album}", (album ?? "").trimmingCharacters(in: .whitespaces)),
            ("{title}", title.trimmingCharacters(in: .whitespaces)),
            ("{id}", id),
        ]
        var base = template
        for (token, value) in tokens { base = base.replacingOccurrences(of: token, with: value) }
        base = sanitize(base)
        // The id was used raw, and a podcast episode's id is its enclosure URL: its slashes made
        // directories of the name (C2-12).
        if base.isEmpty { base = sanitize(id) }
        if base.isEmpty { base = idTag(id) }

        func owner(of name: String) -> String? {
            taken.first { $0.value.caseInsensitiveCompare(name) == .orderedSame }?.key
        }
        var candidate = "\(base).\(ext)"
        guard let first = owner(of: candidate), first != id else { return candidate }
        // A different song has this name. The suffix comes from the id, and the suffixed name
        // is checked too: it was not, and every podcast id began "https:", so every episode got
        // the same "[https:]" suffix and the same name (C2-5).
        let tag = idTag(id)
        candidate = "\(base) [\(tag)].\(ext)"
        var n = 2
        while let other = owner(of: candidate), other != id {
            candidate = "\(base) [\(tag)-\(n)].\(ext)"
            n += 1
        }
        return candidate
    }

    /// A short, filename-safe tag for an id: its first six characters when those are plain
    /// letters and digits (a Subsonic id, as before), otherwise eight hex digits of its hash.
    nonisolated static func idTag(_ id: String) -> String {
        let prefix = String(id.prefix(6))
        if !prefix.isEmpty, prefix.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII }) {
            return prefix
        }
        return SHA256.hash(data: Data(id.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Strip characters illegal in a filename, collapse runs of whitespace, drop leading
    /// dots (no hidden files), and bound the length.
    public nonisolated static func sanitize(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars { scalars.append(illegal.contains(scalar) ? " " : scalar) }
        var s = String(scalars)
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        // Trim whitespace + dangling separator punctuation left when a token is empty
        // (e.g. "{artist} - {title}" with no artist → " - Title" → "Title"; both empty → "").
        // Also drops leading dots so downloads never become hidden files.
        let trimSet = CharacterSet(charactersIn: " -_.–—").union(.whitespaces)
        s = s.trimmingCharacters(in: trimSet)
        if s.count > 180 { s = String(s.prefix(180)).trimmingCharacters(in: trimSet) }
        return s
    }

    // MARK: - Lookup

    public func localURL(for songID: String) -> URL? {
        if let name = manifest[songID] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let legacy = directory.appendingPathComponent("\(songID).mp3")
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : nil
    }

    public func isDownloaded(_ songID: String) -> Bool { downloadedIDs.contains(songID) }
    public func isDownloading(_ songID: String) -> Bool { inFlight.contains(songID) }

    /// What a song row should offer about its offline copy.
    ///
    /// The rule lives here rather than in either app's menu because there are two apps and
    /// several surfaces per app, and a menu that says "Download" on something already
    /// downloaded is exactly the kind of drift this codebase keeps paying for — nine Shuffle
    /// call sites, twelve now-playing indicators. The Mac had this rule and the phone did
    /// not, which is how the phone came to offer a download for a clipping.
    public enum OfflineAction: Equatable, Sendable {
        /// Offer nothing. The audio is already a file here and no server holds a copy, so
        /// there is neither anything to fetch nor a download to evict. Deleting it would be
        /// a delete wearing the word for a cache eviction — clippings live in `ClippingStore`
        /// and are removed there, where the wording can say what it actually does.
        case unavailable
        case download
        /// One is in flight. Distinct from `download` so a surface can show the item without
        /// letting it be started twice, rather than hiding it and appearing to lose it.
        case inProgress
        case remove
    }

    public func offlineAction(for song: NavidromeSong) -> OfflineAction {
        if song.isLocalOnly { return .unavailable }
        if isDownloaded(song.id) { return .remove }
        return isDownloading(song.id) ? .inProgress : .download
    }

    // MARK: - Download

    /// Directory holding persisted resume data for interrupted downloads, so a blip at 95 % of a
    /// long episode resumes from the partial rather than restarting.
    private var resumeDirectory: URL { directory.appendingPathComponent(".resume", isDirectory: true) }

    /// Resume-data file for a song id (id sanitized to a filesystem-safe name).
    private func resumeFileURL(for songID: String) -> URL {
        let safe = songID.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "_" }
        return resumeDirectory.appendingPathComponent(String(safe) + ".resume")
    }

    private func persistedResumeData(for songID: String) -> Data? {
        try? Data(contentsOf: resumeFileURL(for: songID))
    }

    private func saveResumeData(_ data: Data, for songID: String) {
        try? FileManager.default.createDirectory(at: resumeDirectory, withIntermediateDirectories: true)
        // `.atomic`: a resume blob written in place and interrupted is still read back on the
        // next attempt, and URLSession answers a damaged one with a plain failure rather than
        // restarting the download. Rename-into-place means the file is the old blob or the new.
        try? data.write(to: resumeFileURL(for: songID), options: .atomic)
    }

    private func clearResumeData(for songID: String) {
        try? FileManager.default.removeItem(at: resumeFileURL(for: songID))
    }

    /// When installed (iOS), downloads run on a background URLSession that survives
    /// app suspension; enqueue returns immediately and the delegate finalizes.
    @ObservationIgnored public var backgroundEngine: BackgroundDownloadEngine?

    /// Downloads one track's stream to disk (no-op if already present / in flight). Reports live
    /// progress via `downloadProgress` and resumes from persisted partial data when present.
    @discardableResult
    public func download(_ song: NavidromeSong) async -> Bool {
        guard !isDownloaded(song.id), !inFlight.contains(song.id) else { return isDownloaded(song.id) }
        if let backgroundEngine {
            inFlight.insert(song.id)
            downloadProgress[song.id] = 0
            backgroundEngine.enqueue(song, generation: purgeGeneration)
            return true // enqueued; the delegate path finalizes (or records the failure)
        }
        inFlight.insert(song.id)
        downloadProgress[song.id] = 0
        defer {
            inFlight.remove(song.id)
            downloadProgress[song.id] = nil
        }
        var resumed = false
        do {
            // resolveStreamURL handles both library tracks (Subsonic stream id) and client-side
            // podcast episodes (id is the enclosure URL, streamed directly) — so this one path
            // downloads both. Playback then prefers the local file via `localURL(for:)`.
            // Download the ORIGINAL file (download.view for library tracks), not a transcoded
            // stream, so a FLAC library isn't stored as lossy MP3.
            let url = try StreamingPlaybackController.resolveDownloadURL(songID: song.id)
            // Report byte-level progress to the UI.
            let observer = DownloadProgressObserver(songID: song.id) { [weak self] id, fraction in
                Task { @MainActor in if self?.downloadProgress[id] != nil { self?.downloadProgress[id] = fraction } }
            }
            let temp: URL
            let response: URLResponse
            // Resume from persisted partial data if a prior attempt was interrupted.
            if let resume = persistedResumeData(for: song.id) {
                resumed = true
                (temp, response) = try await urlSession.download(resumeFrom: resume, delegate: observer)
            } else {
                var request = URLRequest(url: url)
                for (name, value) in NavidromeConfig.customHeaders(for: url) {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                (temp, response) = try await urlSession.download(for: request, delegate: observer)
            }
            clearResumeData(for: song.id) // completed → the partial is no longer needed
            try finalizeDownload(of: song, temp: temp, response: response)
            return true
        } catch {
            downloadLog
                .error("download \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            // Persist any partial so a retry resumes instead of restarting from zero.
            if let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                saveResumeData(resume, for: song.id)
            } else if resumed {
                // A blob that failed and gave no new one back (damaged, or its partial is gone)
                // would fail the same way on every retry, so the next attempt starts fresh.
                clearResumeData(for: song.id)
            }
            failedDownloads[song.id] = song
            return false
        }
    }

    /// Downloads a set of tracks sequentially (album / playlist). Cooperatively cancellable: a
    /// cancelled enclosing `Task` (e.g. the Downloads screen's Cancel) stops the batch between
    /// items rather than plowing through the whole album. Returns the count actually downloaded.
    ///
    @discardableResult
    public func download(_ songs: [NavidromeSong]) async -> Int {
        var completed = 0
        for song in songs {
            if Task.isCancelled { break }
            if await download(song) { completed += 1 }
        }
        return completed
    }

    /// Validation + commit for a completed download, shared by the in-process path and
    /// the background-session delegate path (which finishes downloads the async caller
    /// never sees — including after an app relaunch).
    ///
    /// URLSession does NOT throw on 4xx/5xx; without validation a 404 or a
    /// reverse-proxy login page would be saved as a completed `.mp3` and then preferred
    /// over streaming forever. The MPL integrity checks also reject error-as-200
    /// envelopes and truncated transcodes, and the file is named from its magic bytes.
    func finalizeDownload(of song: NavidromeSong, temp: URL, response: URLResponse) throws {
        do {
            try Self.validateDownloadResponse(response, fileURL: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        let declaredExt = Self.fileExtension(forContentType: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"))
        let ext = AudioContainer.sniff(atPath: temp.path)?.rawValue ?? declaredExt
        let name = filename(for: song, ext: ext)
        let destination = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        // At the final path, after the move: a download is a copy of what the server has.
        if excludesAudioFromBackup { BackupExclusion.exclude(destination) }
        manifest[song.id] = name
        let entry = DownloadMeta(
            title: song.title, artist: song.artist, album: song.album, albumID: song.albumID,
            duration: song.duration, coverArtID: song.coverArtID, artworkURL: song.artworkURL,
            file: name
        )
        meta[song.id] = entry
        saveManifest()
        saveMeta()
        downloadedIDs.insert(song.id)
        adjustAggregates(entry, delta: 1)
        // Precompute + persist the waveform now, so the full-screen scrubber shows it
        // instantly later (and it survives relaunches).
        let downloadedID = song.id
        Task { _ = await WaveformExtractor.bars(forSongID: downloadedID, url: destination) }
        failedDownloads[song.id] = nil // a retry that succeeds clears the prior failure
        // Keep the download folder under any configured size cap, evicting least-recently-played
        // first. Mark the just-downloaded track as most-recent so a freshly-fetched-but-unplayed
        // file isn't the first thing evicted.
        var lastPlayed = lastPlayedProvider?() ?? [:]
        lastPlayed[song.id] = Date()
        enforceStorageCap(lastPlayed: lastPlayed)
    }

    /// Re-attempt every track whose last download failed (the Downloads screen's "Retry failed").
    /// Self-sufficient — it re-downloads the retained failed songs (resuming from partials where
    /// available), so the caller needs no track lookup.
    public func retryFailed() async {
        for song in failedDownloads.values.sorted(by: { $0.id < $1.id }) {
            if Task.isCancelled { break }
            await download(song)
        }
    }

    /// A download that must not be adopted as a valid file.
    public enum DownloadError: Error, LocalizedError {
        case badStatus(Int)
        case notAudio(String)
        case tooSmall(Int)
        public var errorDescription: String? {
            switch self {
            case .badStatus(let c): return "server returned HTTP \(c)"
            case .notAudio(let t): return "response was \(t), not audio"
            case .tooSmall(let n): return "response too small (\(n) bytes)"
            }
        }
    }

    /// Reject an HTTP error page, a login/redirect stub, or an empty body being saved
    /// as audio: require a 2xx status, a non-text Content-Type, and a plausible size.
    /// Pure/static so it's unit-testable without a session.
    public static func validateDownloadResponse(_ response: URLResponse, fileURL: URL) throws {
        if let http = response as? HTTPURLResponse {
            guard (200 ..< 300).contains(http.statusCode) else {
                throw DownloadError.badStatus(http.statusCode)
            }
            if let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               type.contains("text/html") || type.contains("application/json") || type.contains("text/plain") {
                throw DownloadError.notAudio(type)
            }
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size >= 1024 else { throw DownloadError.tooSmall(size) }
        // MPL integrity checks (see MPL/AudioResponseValidator.swift): catches a Subsonic
        // error-as-200 XML/JSON envelope even when a proxy mangles the Content-Type, and a
        // close-delimited transcode that truncated mid-stream.
        do {
            try AudioResponseValidator.validate(fileAt: fileURL, response: response, songId: "", logger: downloadLog)
        } catch {
            throw DownloadError.notAudio(String(describing: error))
        }
    }

    /// Removes a downloaded track from disk (both templated and legacy names).
    public func delete(_ songID: String) {
        if let name = manifest[songID] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            manifest[songID] = nil
            saveManifest()
        }
        // Legacy "<id>.mp3": only unlink it if we have provenance (a metadata entry we
        // wrote). Never delete a bare file we can't attribute to Baton.
        if meta[songID] != nil {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(songID).mp3"))
        }
        if let entry = meta[songID] { adjustAggregates(entry, delta: -1); meta[songID] = nil; saveMeta() }
        downloadedIDs.remove(songID)
    }

    /// Removes every download this store knows about — files, manifest and metadata.
    ///
    /// For session teardown: leaving a previous account's music on the device is the part
    /// of "disconnect" that most obviously isn't one. Goes through `delete(_:)` per id so
    /// the same provenance rule applies — a bare file Baton didn't write is never unlinked.
    public func deleteAll() {
        for songID in Array(manifest.keys) + Array(meta.keys) where downloadedIDs.contains(songID) || manifest[songID] != nil {
            delete(songID)
        }
        // Anything left in the maps had no file to remove; drop the bookkeeping too.
        manifest.removeAll()
        meta.removeAll()
        downloadedIDs.removeAll()
        saveManifest()
        saveMeta()
        defaults.set(purgeGeneration + 1, forKey: Self.purgeGenerationKey)
        backgroundEngine?.cancelAll()
        inFlight.removeAll()
        downloadProgress.removeAll()
        failedDownloads.removeAll()
        downloadedCollections.removeAll()
        saveCollections()
        // Resume blobs embed the authenticated request URL and the custom headers.
        try? FileManager.default.removeItem(at: resumeDirectory)
    }

    /// Alias for `delete(_:)` — deletes a download's file and drops it from the manifest.
    /// Kept as a distinct name for the Downloads manager's call-site clarity.
    public func remove(id songID: String) { delete(songID) }

    // MARK: - Enumeration (Downloads manager)

    /// Every currently-downloaded track, resolved to its on-disk URL + byte size, with a
    /// display title/artist from the sidecar metadata (falling back to the filename for
    /// legacy downloads). Only entries whose file still exists are returned; sorted by
    /// artist then title for a stable listing.
    public func downloadedItems() -> [DownloadItem] {
        downloadedIDs.compactMap { id -> DownloadItem? in
            guard let url = localURL(for: id) else { return nil }
            let size = Self.fileByteSize(at: url)
            if let m = meta[id] {
                return DownloadItem(
                    id: id, url: url, byteSize: size,
                    title: m.title, artist: m.artist, album: m.album, duration: m.duration,
                    coverArtID: m.coverArtID, artworkURL: m.artworkURL
                )
            }
            // Legacy / externally-added file: derive a readable title from the filename.
            let (artist, title) = Self.parseFilename(url.deletingPathExtension().lastPathComponent)
            return DownloadItem(
                id: id, url: url, byteSize: size,
                title: title, artist: artist, album: nil, duration: nil,
                coverArtID: nil, artworkURL: nil
            )
        }
        .sorted {
            let a = ($0.artist ?? "").localizedCaseInsensitiveCompare($1.artist ?? "")
            return a == .orderedSame ? $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                : a == .orderedAscending
        }
    }

    /// Total bytes of all downloaded files on disk.
    public func totalBytes() -> Int64 {
        downloadedIDs.reduce(0) { sum, id in
            sum + (localURL(for: id).map { Self.fileByteSize(at: $0) } ?? 0)
        }
    }

    /// Optional download size cap in bytes (0 = unlimited). When set, the store evicts the
    /// least-recently-played downloads until the total fits.
    public static let storageCapKey = "baton.downloads.storageCapBytes"
    public var storageCapBytes: Int64 {
        get { Int64(defaults.integer(forKey: Self.storageCapKey)) }
        set { defaults.set(Int(newValue), forKey: Self.storageCapKey) }
    }

    /// Pure LRU planner: which ids to evict so `items` fits under `capBytes`, dropping the
    /// least-recently-played first (a never-played download counts as oldest). Returns [] when
    /// the cap is unlimited (≤0) or the total already fits. Unit-tested in isolation.
    public static func evictionPlan(items: [(id: String, bytes: Int64)], lastPlayed: [String: Date], capBytes: Int64) -> [String] {
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        guard capBytes > 0, total > capBytes else { return [] }
        let ordered = items.sorted { (lastPlayed[$0.id] ?? .distantPast) < (lastPlayed[$1.id] ?? .distantPast) }
        var evict: [String] = []
        var running = total
        for item in ordered where running > capBytes {
            evict.append(item.id)
            running -= item.bytes
        }
        return evict
    }

    /// Enforce `storageCapBytes` by deleting the least-recently-played downloads. `lastPlayed`
    /// maps a download id to its last listen time (supplied by the caller from play history, so
    /// this stays decoupled). No-op when the cap is unlimited or everything fits.
    @discardableResult
    public func enforceStorageCap(lastPlayed: [String: Date]) -> [String] {
        let items = downloadedItems().map { (id: $0.id, bytes: $0.byteSize) }
        let evict = Self.evictionPlan(items: items, lastPlayed: lastPlayed, capBytes: storageCapBytes)
        for id in evict { delete(id) }
        return evict
    }

    /// Byte size of a single file (0 if unreadable).
    public nonisolated static func fileByteSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// Split a `"{artist} - {title}"` filename back into its parts (best effort; the whole
    /// string is the title when there's no ` - ` separator).
    public nonisolated static func parseFilename(_ base: String) -> (artist: String?, title: String) {
        if let range = base.range(of: " - ") {
            let artist = String(base[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let title = String(base[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !artist.isEmpty, !title.isEmpty { return (artist, title) }
        }
        return (nil, base)
    }

    // MARK: - Persistence

    private var manifestURL: URL { directory.appendingPathComponent(Self.manifestName) }
    private var metaURL: URL { directory.appendingPathComponent(Self.metaName) }
    private var collectionsURL: URL { directory.appendingPathComponent(Self.collectionsName) }

    // Versioned, corruption-safe sidecars: a corrupt file is preserved aside, not
    // silently wiped over on the next save; a write failure is logged, never swallowed.
    private var collectionsStore: VersionedStore<[String: Set<String>]> { VersionedStore(fileURL: collectionsURL) }
    private var manifestStore: VersionedStore<[String: String]> { VersionedStore(fileURL: manifestURL) }
    private var metaStore: VersionedStore<[String: DownloadMeta]> { VersionedStore(fileURL: metaURL) }

    private func loadCollections() { downloadedCollections = collectionsStore.load() ?? [:] }
    private func saveCollections() { collectionsStore.save(downloadedCollections) }
    private func loadManifest() { manifest = manifestStore.load() ?? [:] }
    private func saveManifest() { manifestStore.save(manifest) }
    private func loadMeta() { meta = metaStore.load() ?? [:] }
    private func saveMeta() { metaStore.save(meta) }

    private func ensureDirectoryAndRescan() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        loadManifest()
        loadMeta()
        loadCollections()

        var ids = Set<String>()
        // Templated downloads tracked by the manifest (only those whose file still exists).
        for (id, name) in manifest
            where FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        {
            ids.insert(id)
        }
        // Legacy "<id>.mp3" files not referenced by the manifest. Only adopt files we
        // can attribute to Baton — a metadata sidecar entry, or a basename shaped like a
        // Subsonic id — so pointing the download folder at an existing music library
        // never adopts (and later lets the user delete via Remove) their own files.
        let manifestFiles = Set(manifest.values)
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in onDisk where file.hasSuffix(".mp3") && !manifestFiles.contains(file) {
            let id = (file as NSString).deletingPathExtension
            if meta[id] != nil || Self.isPlausibleSubsonicID(id) {
                ids.insert(id)
            }
        }
        // A download the metadata sidecar still vouches for, whose manifest row is gone.
        if readoptOrphanedDownloads(onDisk: onDisk, into: &ids) { saveManifest() }
        downloadedIDs = ids
        rebuildAggregates()
        excludeOwnDownloadsFromBackup()
    }

    /// Mark downloads already on disk, which a build before DOC-24 left in the backup.
    ///
    /// Only files this store has claimed, never every audio file in the folder: the folder can
    /// be one the owner picked, holding their own music, and those are not ours to drop
    /// from a backup. Runs on every rescan rather than once behind a flag, since it costs one
    /// resource read per download and also covers a folder switched to later.
    private func excludeOwnDownloadsFromBackup() {
        guard excludesAudioFromBackup else { return }
        let owned = downloadedIDs.compactMap { localURL(for: $0) }.filter(BackupExclusion.isAudio)
        let marked = BackupExclusion.exclude(owned)
        if marked > 0 { downloadLog.notice("excluded \(marked) downloads from backup") }
    }

    /// Give an audio file its song id back when the manifest row that named it is gone.
    ///
    /// The manifest is the only thing mapping a song id to a templated filename, so a torn
    /// write that costs us that file (it is quarantined and the store starts empty) makes a
    /// full download folder read as empty while every audio file is still sitting in it. The
    /// metadata sidecar is a second record of what Baton downloaded, under the same ids, so it
    /// can name the files again and the rebuilt manifest is written back.
    ///
    /// Three ways to pair a file with an id, most trustworthy first: the filename recorded in
    /// the sidecar entry itself (downloads written by this build and later); the filename the
    /// current template renders for that entry; and, for one entry only, a filename that parses
    /// back to the same artist and title. Nothing else is claimed, which is what keeps a folder
    /// of the user's own music from being adopted and then offered for deletion.
    ///
    /// Returns whether the manifest changed.
    private func readoptOrphanedDownloads(onDisk: [String], into ids: inout Set<String>) -> Bool {
        let audio = Set(AudioContainer.allCases.map(\.rawValue))
        var unclaimed = Set(onDisk.filter { audio.contains(($0 as NSString).pathExtension.lowercased()) })
        unclaimed.subtract(manifest.values)
        let orphans = meta.keys.filter { !ids.contains($0) }.sorted()
        guard !unclaimed.isEmpty, !orphans.isEmpty else { return false }

        // Artist and title of every file still unclaimed, for the last resort. Only a name that
        // exactly one entry could have produced is used, so an album of same-titled takes is
        // left alone rather than paired at random.
        var byParsedName: [String: [String]] = [:]
        for file in unclaimed {
            let parsed = Self.parseFilename((file as NSString).deletingPathExtension)
            byParsedName[Self.nameKey(artist: parsed.artist, title: parsed.title), default: []].append(file)
        }

        var changed = false
        for id in orphans {
            guard let entry = meta[id] else { continue }
            let candidates = [entry.file].compactMap { $0 }
                + audio.sorted().map {
                    Self.renderFilename(
                        template: filenameTemplate, artist: entry.artist, album: entry.album,
                        title: entry.title, id: id, taken: [:], ext: $0
                    )
                }
            var match = candidates.first { unclaimed.contains($0) }
            if match == nil,
               let sameName = byParsedName[Self.nameKey(artist: entry.artist, title: entry.title)],
               sameName.count == 1, unclaimed.contains(sameName[0]) {
                match = sameName[0]
            }
            guard let match else { continue }
            manifest[id] = match
            unclaimed.remove(match)
            ids.insert(id)
            changed = true
            downloadLog.notice("re-adopted download \(id, privacy: .public) from its file on disk")
        }
        return changed
    }

    /// Case- and punctuation-insensitive key for pairing a filename with a metadata entry.
    /// Both sides go through `sanitize`, because the name on disk has already been through it.
    private static func nameKey(artist: String?, title: String) -> String {
        let artist = sanitize(artist ?? "").lowercased()
        return "\(artist)\u{1F}\(sanitize(title).lowercased())"
    }

    /// A bare "<id>.mp3" is adopted as a legacy download only if its basename looks like
    /// a Subsonic/Navidrome id (id-like charset, no spaces, reasonably long) — this
    /// rejects a user's own music files such as "01 - Song.mp3".
    public static func isPlausibleSubsonicID(_ s: String) -> Bool {
        guard s.count >= 16, s.count <= 64 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Recomputes the per-album downloaded-track counts from scratch (called after a rescan).
    private func rebuildAggregates() {
        var albums: [String: Int] = [:]
        for id in downloadedIDs {
            guard let entry = meta[id], let albumID = entry.albumID, !albumID.isEmpty else { continue }
            albums[albumID, default: 0] += 1
        }
        downloadedAlbumCounts = albums
    }
}

/// Observes a single download task's byte-progress and forwards the completed fraction (0…1) to a
/// callback keyed by song id, so the store can publish a live progress bar instead of an opaque
/// spinner. Passed as the per-task delegate to `URLSession.download(from:delegate:)`.
private final class DownloadProgressObserver: NSObject, URLSessionTaskDelegate {
    private let songID: String
    private let onProgress: @Sendable (String, Double) -> Void
    private var observation: NSKeyValueObservation?

    public init(songID: String, onProgress: @escaping @Sendable (String, Double) -> Void) {
        self.songID = songID
        self.onProgress = onProgress
    }

    public func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [songID, onProgress] progress, _ in
            onProgress(songID, progress.fractionCompleted)
        }
    }
}

extension MusicDownloadStore {
    /// Delegate entry: validation + commit for a background-completed download.
    public func completeBackgroundDownload(song: NavidromeSong, temp: URL, response: URLResponse,
                                           generation: Int? = nil) {
        if (generation ?? 0) != purgeGeneration {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        inFlight.remove(song.id)
        downloadProgress[song.id] = nil
        clearResumeData(for: song.id)
        do {
            try finalizeDownload(of: song, temp: temp, response: response)
        } catch {
            failedDownloads[song.id] = song
        }
    }

    public func noteBackgroundProgress(id: String, fraction: Double) {
        guard inFlight.contains(id) else { return }
        downloadProgress[id] = fraction
    }

    public func noteBackgroundFailure(_ song: NavidromeSong, resumeData: Data? = nil, generation: Int? = nil) {
        if (generation ?? 0) != purgeGeneration { return }
        inFlight.remove(song.id)
        downloadProgress[song.id] = nil
        if let resumeData { saveResumeData(resumeData, for: song.id) }
        failedDownloads[song.id] = song
    }

    /// A task found alive after relaunch — resurrect its in-flight UI state.
    public func noteBackgroundRestored(_ song: NavidromeSong, generation: Int? = nil) {
        guard !isDownloaded(song.id), (generation ?? 0) == purgeGeneration else { return }
        inFlight.insert(song.id)
        if downloadProgress[song.id] == nil { downloadProgress[song.id] = 0 }
    }
}
