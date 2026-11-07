import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import Observation
import OSLog

private let addedMusicLog = Logger(subsystem: "io.tonebox.baton", category: "AddedMusic")

/// Tracks kept on this device only (`specs/add-music.md`, "Keep on this device"): a file a person
/// added that has no music server behind it, because the Baton server is not set up to add music
/// or because they chose to keep it here.
///
/// **It plays through the ordinary player with no new machinery**, exactly as a clipping does: a
/// track's id is its `file://` URL, which `MediaKind` classifies as `.localFile`, so the player
/// reads the file and every server action already stands down for it (`NavidromeSong.isLocalOnly`):
/// no scrobble, no share, no like, no download, no server playlist.
///
/// **Deliberately not `ClippingStore`.** Clippings travel between the household's devices through
/// the Baton server and a shared ledger; a device-only track must not go anywhere. Same shape
/// otherwise: one folder, the audio and a JSON sidecar per track, no central index whose damage
/// would lose everything.
@MainActor
@Observable
public final class AddedMusicStore {

    public struct Track: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var title: String
        public var artist: String?
        public var album: String?
        public var track: Int?
        public var durationSeconds: Double?
        public var sha256: String
        public var format: String
        public var addedAt: Date
        /// The name it came in with, for "where did this come from".
        public var originalName: String?

        public init(id: String, title: String, artist: String?, album: String?, track: Int?,
                    durationSeconds: Double?, sha256: String, format: String, addedAt: Date,
                    originalName: String?) {
            self.id = id
            self.title = title
            self.artist = artist
            self.album = album
            self.track = track
            self.durationSeconds = durationSeconds
            self.sha256 = sha256
            self.format = format
            self.addedAt = addedAt
            self.originalName = originalName
        }
    }

    public struct Item: Identifiable, Equatable, Sendable {
        public var track: Track
        public var url: URL
        public var id: String { track.id }
        public var isPresent: Bool { FileManager.default.fileExists(atPath: url.path) }

        /// What the player is handed: the file URL as the id, which is what makes it play from
        /// disk and keeps it out of every server action.
        public var asSong: NavidromeSong {
            var song = NavidromeSong(id: url.absoluteString, title: track.title, artist: track.artist,
                                     album: track.album, duration: track.durationSeconds.map { Int($0.rounded()) },
                                     coverArtID: nil)
            song.track = track.track
            song.suffix = track.format
            return song
        }
    }

    public enum StoreError: LocalizedError, Equatable {
        case duplicate(String)
        case couldNotStore(String)

        public var errorDescription: String? {
            switch self {
            case let .duplicate(title): "“\(title)” is already on this device."
            case let .couldNotStore(reason): "The track could not be kept on this device: \(reason)"
            }
        }
    }

    /// The sentence every list of these shows, so the limits are said where the tracks are.
    public nonisolated static let deviceOnlyNote =
        "Only on this device. These can't be shared, scrobbled, liked or added to playlists on your music server."

    public private(set) var items: [Item] = []

    private let directory: URL
    private let excludesAudioFromBackup: Bool
    private var loaded = false

    /// Backed up on every platform, unlike clippings: a track kept here may be the only copy the
    /// person has (a download from a link, a file since deleted), so losing it with the phone
    /// would lose it for good. `excludesAudioFromBackup` stays for tests.
    public init(directory: URL? = nil, excludesAudioFromBackup: Bool = false) {
        self.directory = directory ?? BatonStorage.supportSubdirectory("AddedMusic")
        self.excludesAudioFromBackup = excludesAudioFromBackup
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    public func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        reload()
    }

    /// Newest first.
    public func reload() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        items = names.filter { $0.hasSuffix(".json") }.compactMap { name -> Item? in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let track = try? decoder.decode(Track.self, from: data),
                  track.id == String(name.dropLast(5)) else { return nil }
            return Item(track: track, url: audioURL(track))
        }
        .sorted { $0.track.addedAt > $1.track.addedAt }
    }

    public func item(sha256: String) -> Item? {
        loadIfNeeded()
        return items.first { $0.track.sha256 == sha256 }
    }

    public func item(forSongID songID: String) -> Item? {
        loadIfNeeded()
        return items.first { $0.asSong.id == songID }
    }

    /// Keep a copy of `source` here. Copied, not moved: the caller's file (a pick from Files, a
    /// download in a temporary folder) stays the caller's to tidy. Refuses bytes already kept.
    @discardableResult
    public func add(copying source: URL, title: String, artist: String?, album: String?, track: Int?,
                    durationSeconds: Double?, sha256: String, format: LibraryImportContract.Format,
                    originalName: String?, now: Date = Date()) throws -> Item {
        loadIfNeeded()
        if let existing = items.first(where: { $0.track.sha256 == sha256 }) {
            throw StoreError.duplicate(existing.track.title)
        }
        let record = Track(id: UUID().uuidString.lowercased(), title: title,
                           artist: artist?.isEmpty == true ? nil : artist,
                           album: album?.isEmpty == true ? nil : album,
                           track: track, durationSeconds: durationSeconds, sha256: sha256,
                           format: format.rawValue, addedAt: now, originalName: originalName)
        let destination = audioURL(record)
        let staging = directory.appendingPathComponent(".\(record.id).part")
        do {
            try FileManager.default.copyItem(at: source, to: staging)
            try FileManager.default.moveItem(at: staging, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw StoreError.couldNotStore(error.localizedDescription)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(record).write(to: directory.appendingPathComponent("\(record.id).json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw StoreError.couldNotStore(error.localizedDescription)
        }
        if excludesAudioFromBackup { BackupExclusion.exclude(destination) }
        reload()
        addedMusicLog.notice("kept a track on this device")
        return Item(track: record, url: destination)
    }

    public func remove(id: String) {
        loadIfNeeded()
        guard let item = items.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: item.url)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(id).json"))
        reload()
    }

    public var totalBytes: Int {
        items.reduce(0) { total, item in
            total + (((try? FileManager.default.attributesOfItem(atPath: item.url.path))?[.size] as? Int) ?? 0)
        }
    }

    private func audioURL(_ track: Track) -> URL {
        let format = LibraryImportContract.Format(fileExtension: track.format)?.rawValue ?? "m4a"
        return directory.appendingPathComponent("\(track.id).\(format)")
    }
}
