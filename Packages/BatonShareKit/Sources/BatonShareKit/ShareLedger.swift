import Foundation

/// What one install remembers about the shares it sent (spec §1, plan §5).
///
/// The server never holds a share's key, so only this device can show its link again. The
/// ledger is that memory: one record per share with the key, plus the last stats the server
/// reported, and the failures waiting to be reported with the next create (`recentFailures`).
/// It is a plain value saved as one JSON file, so the Mac, the iPhone and the tests all use the
/// same code, and a corrupt file costs the list rather than a crash.
public struct ShareLedger: Codable, Equatable, Sendable {
    public struct Record: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        /// The link with its key: `https://<share server>/s/<id>#<key>`.
        public var link: String
        public var songID: String
        public var title: String
        public var artist: String
        public var isPrivate: Bool
        public var createdAt: Date
        public var expiresAt: Date
        /// The server's last word on this share, from `GET /v1/share/shares`. `nil` until the
        /// list is first refreshed after sending.
        public var summary: ShareSummary?
        public var kind: ShareInvitation.Kind?
        public var songIDs: [String]?
        public var mixtapeSummary: MixtapeSummary?
        /// A whole-book link's last summary from `GET /v1/share/books` (kind `.book`).
        public var bookSummary: BookSummary?
        /// An album or playlist link (specs/collection-sharing.md): a `/b/` link, so `kind` stays
        /// `.book` and the record lives in the books file, which every app that reads it decodes
        /// with this key ignored. Kept here as well as in `bookSummary` because a released app
        /// that rewrites the books file drops both; the next refresh brings the summary's back.
        public var collection: ShareCollectionKind?
        /// The album or playlist kind, from the service's last word or from when it was made.
        public var collectionKind: ShareCollectionKind? {
            guard containerKind == .book else { return nil }
            return bookSummary?.kind ?? collection
        }
        public var containerKind: ShareInvitation.Kind { kind ?? .song }
        public var identity: String { "\(containerKind.rawValue):\(id)" }

        public init(id: String, link: String, songID: String, title: String, artist: String,
                    isPrivate: Bool, createdAt: Date, expiresAt: Date, summary: ShareSummary? = nil, kind: ShareInvitation.Kind? = nil, songIDs: [String]? = nil, mixtapeSummary: MixtapeSummary? = nil,
                    bookSummary: BookSummary? = nil, collection: ShareCollectionKind? = nil) {
            self.id = id
            self.link = link
            self.songID = songID
            self.title = title
            self.artist = artist
            self.isPrivate = isPrivate
            self.createdAt = createdAt
            self.expiresAt = expiresAt
            self.summary = summary
            self.kind = kind
            self.songIDs = songIDs
            self.mixtapeSummary = mixtapeSummary
            self.bookSummary = bookSummary
            self.collection = collection
        }

        public var status: ShareStatus { summary?.status ?? (expiresAt <= Date() ? .expired : .ready) }

        /// The server that made this link, read from the link itself. Shared Links lists, extends
        /// and revokes each link there, whatever share server is set now, so links made before
        /// the setting existed, or before it changed, stay manageable.
        public var origin: URL? { URL(string: link).flatMap(ShareServer.origin(of:)) }

        /// An owned held copy remains revocable even after its old public calendar expiry.
        public var isHeldForReview: Bool {
            summary?.actionRequired != nil && (status == .ready || status == .pending)
        }

        /// Whether the link can still be played, so "Copy link again" and "Extend" make sense.
        public func isLive(now: Date = Date()) -> Bool {
            let status = summary?.status ?? .ready
            return !isHeldForReview && (status == .ready || status == .pending) && expiresAt > now
        }
    }

    public private(set) var records: [Record] = []
    public private(set) var pendingFailures: [ShareFailureReport] = []

    public init() {}

    /// Every server this device's links live on, in the order their newest link appears.
    public var origins: [URL] {
        var seen = Set<URL>()
        return records.compactMap(\.origin).filter { seen.insert($0).inserted }
    }

    /// Whether `record` belongs to the server whose list is being merged: every record when
    /// no server is named.
    private static func belongs(_ record: Record, to origin: URL?) -> Bool {
        origin == nil || record.origin == origin
    }

    // Whole-book records never go into the ledger file itself. A released app decodes that file
    // with a `Kind` that knows only songs and mixtapes, and one record it cannot read costs the
    // whole list; so book records live in their own file beside it (`booksURL`), which only apps
    // that know books read, and the two are joined in memory.
    enum CodingKeys: String, CodingKey { case records, pendingFailures }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        records = try container.decode([Record].self, forKey: .records)
        pendingFailures = try container.decode([ShareFailureReport].self, forKey: .pendingFailures)
    }

    /// Songs and mixtapes only, exactly what a released app's decoder reads.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(records.filter { $0.containerKind != .book }, forKey: .records)
        try container.encode(pendingFailures, forKey: .pendingFailures)
    }

    /// Newest first.
    public mutating func add(_ record: Record) {
        records.removeAll { $0.identity == record.identity }
        records.insert(record, at: 0)
    }

    public mutating func remove(id: String, kind: ShareInvitation.Kind = .song) {
        records.removeAll { $0.id == id && $0.containerKind == kind }
    }

    /// Folds the server's list into the ledger. Stats, status, expiry and reactions come from
    /// the server; the link and the song come from here, because only here has them. A share the
    /// server no longer lists (purged after its retention) is dropped once it has ended; a live
    /// one is kept, since a missing row then means a server problem, not a finished share.
    /// `origin` names the server the list came from; links on other servers are left alone.
    public mutating func merge(_ summaries: [ShareSummary], origin: URL? = nil, now: Date = Date()) {
        let byID = Dictionary(summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        records = records.compactMap { record in
            var record = record
            guard record.containerKind == .song, Self.belongs(record, to: origin) else { return record }
            if let summary = byID[record.id] {
                record.summary = summary
                if let expiry = ShareDate.date(summary.expiresAt) { record.expiresAt = expiry }
                return record
            }
            return record.isLive(now: now) ? record : nil
        }
    }

    /// Updates one record from a single summary (after extend or a play-cap change).
    public mutating func update(_ summary: ShareSummary, origin: URL? = nil) {
        guard let index = records.firstIndex(where: {
            $0.id == summary.id && $0.containerKind == .song && Self.belongs($0, to: origin)
        }) else { return }
        records[index].summary = summary
        if let expiry = ShareDate.date(summary.expiresAt) { records[index].expiresAt = expiry }
    }

    public mutating func mergeMixtapes(_ summaries: [MixtapeSummary], origin: URL? = nil, now: Date = Date()) {
        let byID = Dictionary(summaries.map { ($0.share.id, $0) }, uniquingKeysWith: { first, _ in first })
        records = records.compactMap { original in
            guard original.containerKind == .mixtape, Self.belongs(original, to: origin) else { return original }
            var record = original
            if let value = byID[record.id] {
                record.summary = value.share; record.mixtapeSummary = value
                record.expiresAt = ShareDate.date(value.share.expiresAt) ?? record.expiresAt
                return record
            }
            return record.isLive(now: now) || record.isHeldForReview ? record : nil
        }
    }
    public mutating func updateMixtape(_ summary: MixtapeSummary, origin: URL? = nil) {
        guard let index = records.firstIndex(where: {
            $0.id == summary.share.id && $0.containerKind == .mixtape && Self.belongs($0, to: origin)
        }) else { return }
        records[index].summary = summary.share; records[index].mixtapeSummary = summary
        records[index].expiresAt = ShareDate.date(summary.share.expiresAt) ?? records[index].expiresAt
    }

    /// Folds the service's book list into the ledger, as `mergeMixtapes` does for mixtapes: the
    /// link and the key come from here, status, expiry and listeners from the service. A book the
    /// service no longer lists is kept while it is live or held, and dropped once it has ended.
    public mutating func mergeBooks(_ summaries: [BookSummary], origin: URL? = nil, now: Date = Date()) {
        let byID = Dictionary(summaries.map { ($0.share.id, $0) }, uniquingKeysWith: { first, _ in first })
        records = records.compactMap { original in
            guard original.containerKind == .book, Self.belongs(original, to: origin) else { return original }
            var record = original
            if let value = byID[record.id] {
                record.summary = value.share; record.bookSummary = Self.keepingContents(of: record.bookSummary, in: value)
                record.expiresAt = ShareDate.date(value.share.expiresAt) ?? record.expiresAt
                return record
            }
            return record.isLive(now: now) || record.isHeldForReview ? record : nil
        }
    }

    public mutating func updateBook(_ summary: BookSummary, origin: URL? = nil) {
        guard let index = records.firstIndex(where: {
            $0.id == summary.share.id && $0.containerKind == .book && Self.belongs($0, to: origin)
        }) else { return }
        records[index].summary = summary.share
        records[index].bookSummary = Self.keepingContents(of: records[index].bookSummary, in: summary)
        records[index].expiresAt = ShareDate.date(summary.share.expiresAt) ?? records[index].expiresAt
    }

    /// The service counts the chapters (an album's or playlist's songs) and the read-along text
    /// it still holds, and an ended link holds none: revoke and expiry delete them. So once the
    /// link has ended, the row keeps what it last knew was shared rather than "0 songs"
    /// While the link is live the service's count stands.
    static func keepingContents(of previous: BookSummary?, in incoming: BookSummary) -> BookSummary {
        guard let previous, incoming.share.status == .revoked || incoming.share.status == .expired,
              incoming.chapterCount == 0 else { return incoming }
        var kept = incoming
        kept.chapterCount = previous.chapterCount
        kept.hasText = incoming.hasText || previous.hasText
        return kept
    }

    // MARK: - Failures waiting to be reported

    /// Queues a failure that never reached the server, to be reported with the next create.
    public mutating func noteFailure(_ reason: String) {
        let reason = ShareFailureReport.reasons.contains(reason) ? reason : "other"
        pendingFailures.append(ShareFailureReport(reason: reason))
        if pendingFailures.count > ShareLimits.maxRecentFailures {
            pendingFailures.removeFirst(pendingFailures.count - ShareLimits.maxRecentFailures)
        }
    }

    /// The queued failures, cleared: call when a create has carried them.
    public mutating func takeFailures() -> [ShareFailureReport] {
        defer { pendingFailures = [] }
        return pendingFailures
    }

    // MARK: - Persistence

    /// The ledger and, joined to it, the book links kept beside it (`booksURL`).
    public static func load(from url: URL) -> ShareLedger {
        var ledger = ShareLedger()
        if let data = try? Data(contentsOf: url) {
            if let decoded = try? decoder.decode(ShareLedger.self, from: data) { ledger = decoded }
            else if !data.isEmpty { keepAside(data, of: url) }
        }
        ledger.join(books: loadBooks(beside: url))
        return ledger
    }

    /// An unreadable ledger (damage, or a newer app's file opened by an older one) starts empty,
    /// and the next save replaces it. Its links' keys exist nowhere else, so its bytes are copied
    /// to `<name>.corrupt-<timestamp>` first, once per distinct content.
    private static func keepAside(_ data: Data, of url: URL) {
        let prefix = url.lastPathComponent + ".corrupt-"
        let dir = url.deletingLastPathComponent()
        let existing = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        guard !existing.contains(where: { $0.lastPathComponent.hasPrefix(prefix) && (try? Data(contentsOf: $0)) == data }) else { return }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var aside = dir.appendingPathComponent(prefix + stamp)
        if FileManager.default.fileExists(atPath: aside.path) { aside = dir.appendingPathComponent(prefix + stamp + "-" + UUID().uuidString) }
        try? ShareUploadStore.writeProtected(data, to: aside)
    }

    /// Written atomically and readable only by this user: the file holds every link's key. Book
    /// links go to their own file beside it.
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ShareUploadStore.writeProtected(Self.encoder.encode(self), to: url)
        try saveBooks(beside: url)
    }

    /// `SongShares.json` → `SongShares.books.json`: the book links, which released apps never open.
    public static func booksURL(beside url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".books.json")
    }

    private struct BookFile: Codable {
        var version = 1
        var records: [Record]
    }

    /// Like the ledger, an unreadable books file (damage, or a newer app's version) loads as no
    /// books and the next save replaces it, so its bytes are kept aside first.
    static func loadBooks(beside url: URL) -> [Record] {
        let target = booksURL(beside: url)
        guard let data = try? Data(contentsOf: target) else { return [] }
        guard let file = try? decoder.decode(BookFile.self, from: data), file.version == 1 else {
            if !data.isEmpty { keepAside(data, of: target) }
            return []
        }
        return file.records.filter { $0.containerKind == .book }
    }

    /// Writes this ledger's book links beside `url`, protected like the ledger. Call it wherever
    /// the ledger file is written by other means (`ShareUploadStore.saveLedger`), so book changes
    /// are kept too. Nothing is written for a ledger that never had a book.
    public func saveBooks(beside url: URL) throws {
        let books = records.filter { $0.containerKind == .book }
        let target = Self.booksURL(beside: url)
        guard !books.isEmpty || FileManager.default.fileExists(atPath: target.path) else { return }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ShareUploadStore.writeProtected(Self.encoder.encode(BookFile(records: books)), to: target)
    }

    /// Both lists are newest first; the ledger's own order is kept exactly, and each book goes in
    /// before the first record that is not newer than it.
    mutating func join(books stored: [Record]) {
        guard !stored.isEmpty else { return }
        let main = records.filter { $0.containerKind != .book }
        // A book record found in the ledger file itself (never written there by this code) is
        // kept unless the books file has it too, and moves there on the next save.
        let known = Set(stored.map(\.identity))
        let books = (stored + records.filter { $0.containerKind == .book && !known.contains($0.identity) })
            .sorted { $0.createdAt > $1.createdAt }
        var merged = [Record](), i = 0, j = 0
        merged.reserveCapacity(main.count + books.count)
        while i < main.count || j < books.count {
            if j < books.count, i == main.count || books[j].createdAt > main[i].createdAt {
                merged.append(books[j]); j += 1
            } else {
                merged.append(main[i]); i += 1
            }
        }
        records = merged
    }

    static var encoder: JSONEncoder {
        // Dates as Foundation's own reference-date seconds: lossless, so a save and a load give
        // back exactly what was saved (ISO 8601 drops the fraction of a second).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder {
        JSONDecoder()
    }
}

/// The small pieces of the composer and the Shared Links list that are the same on both apps.
public enum SharePresentation {
    /// ShareLink supplies the complete URL as its item. Repeating it in the message
    /// creates a second rich-link preview in Messages; metadata belongs to that preview.
    public static func message(note: String) -> String? {
        let message = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    /// Downsamples a waveform (any number of non-negative amplitudes) to the 0–255 peaks the
    /// player draws, normalized so the loudest bucket is 255. `count` buckets, each the maximum
    /// of its slice, so a transient is not averaged away.
    public static func peaks(_ samples: [Float], count: Int = 200) -> [Int] {
        guard !samples.isEmpty, count > 0 else { return [] }
        let buckets = min(count, samples.count)
        var maxima = [Float](repeating: 0, count: buckets)
        for (index, sample) in samples.enumerated() {
            let bucket = min(buckets - 1, index * buckets / samples.count)
            maxima[bucket] = max(maxima[bucket], abs(sample.isFinite ? sample : 0))
        }
        let loudest = maxima.max() ?? 0
        guard loudest > 0 else { return [Int](repeating: 0, count: buckets) }
        return maxima.map { Int(($0 / loudest * 255).rounded()) }
    }

    /// "Expires in 6 days", "Expires in 3 hours", "Expired".
    public static func expiry(_ date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "Expired" }
        let days = Int(seconds / 86400)
        if days >= 1 { return "Expires in \(days) day\(days == 1 ? "" : "s")" }
        let hours = max(1, Int(seconds / 3600))
        return "Expires in \(hours) hour\(hours == 1 ? "" : "s")"
    }

    /// "Opened 3 · Played 2", the row's stats line, from what the server counted.
    public static func stats(_ stats: ShareStats) -> String {
        var parts = ["Opened \(stats.opens)", "Played \(stats.plays)"]
        if stats.completed > 0 { parts.append("Finished \(stats.completed)") }
        return parts.joined(separator: " · ")
    }
}
