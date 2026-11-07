import BatonPlaybackKit
import BatonShareKit
import BatonSubsonicKit
import BatonSubsonicModels
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Where the share server address is set, for messages that send the person there. On the Mac
/// it is the Sharing section of the About pane; on the iPhone, the Share Server row in Settings'
/// Sharing section. A Settings path that does not exist sends the person looking for nothing.
enum ShareServerLocation {
    #if os(macOS)
    static let path = "Settings → About → Sharing"
    #else
    static let path = "Settings → Sharing → Share Server"
    #endif
}

/// Where Shared Links is, for the hint after a link is made. It is not in the same place on the
/// two apps, and a Settings path that does not exist sends the person looking for nothing.
enum SharedLinksLocation {
    #if os(macOS)
    static let path = "Settings → About → Sharing → Show Shared Links…"
    #else
    static let path = "Settings → Sharing → Shared Links"
    #endif
}

/// Sharing a song with someone outside the LAN (docs/plan-song-sharing.md, specs/song-sharing.md).
///
/// One object for both apps, because everything here is the same on both: fetch the song from
/// the owner's own server, take its waveform and its artwork's colour, render the preview card,
/// seal, upload, and remember the link. The protocol itself (`PreparedShare`, `ShareClient`,
/// `ShareLedger`) lives in BatonShareKit, where it is tested on Linux against the real service;
/// this file is only what needs Apple frameworks or the app's own caches.
///
/// Nothing starts unless someone presses Share (or asks the music friend to, after sharing
/// once by hand). On iOS only, an explicitly started upload may finish in the background.
/// The ledger is otherwise refreshed when Shared Links is opened.
@MainActor
@Observable
final class SongSharing {
    static let shared = SongSharing()

    /// The install secret (spec §1), in the same Keychain the server credentials use.
    static let secretAccount = "baton.share.installSecret"
    /// The name the composer remembers for "From".
    static let fromKey = "baton.share.fromName"
    /// Set once the first-share disclosure has been shown and a share sent. The music friend's
    /// `music_share` refuses until it is, so an agent can never be the first to send a song out.
    static let disclosureKey = "baton.share.disclosureSeen"
    static let consentRequiredMessage = "Share a song once from Baton itself first (Share… in any song's menu), so the owner has seen where a shared song goes. After that, this tool can create links."

    /// The share server, set up under Settings, Sharing (specs/self-hosted-services-gating.md,
    /// section 4). Empty by default: Baton has no share server of its own to offer, and with
    /// none set every share entry point refuses before any request. Synced between the user's
    /// devices like the Baton server address (`PreferenceSync.syncedKeys`).
    nonisolated static let serverKey = "baton.share.serverURL"
    /// What an agent tool says when sharing is not set up. No request has been made.
    static let notSetUpMessage = "Sharing isn't set up. It needs a share server of your own: the owner enters its address in \(ShareServerLocation.path). Nothing was uploaded."

    private(set) var ledger: ShareLedger
    private(set) var isRefreshing = false
    /// Where the share in progress has got to, for the composer. `nil` when none is running.
    private(set) var stage: Stage?
    /// The last refresh's failure, for the Shared Links list. `nil` when it worked.
    private(set) var refreshError: String?
    /// Whole-book links staged on this device whose upload has not finished, newest first:
    /// Retry Upload continues each as the same link.
    private(set) var pendingBooks: [PendingBook] = []
    #if os(iOS)
    private(set) var pendingUploadCount = 0
    @ObservationIgnored private lazy var backgroundUploader: BackgroundShareUploadEngine = {
        let engine = BackgroundShareUploadEngine(
            directory: ledgerURL.deletingLastPathComponent().appendingPathComponent("PendingSongShares"),
            ledgerURL: ledgerURL)
        engine.onLedgerChanged = { [weak self] ledger in
            self?.ledger = ledger
            if !ledger.records.isEmpty { BatonStorage.defaults.set(true, forKey: SongSharing.disclosureKey) }
        }
        engine.onCreated = { [weak self] in
            guard let self else { return }
            _ = self.ledger.takeFailures()
            self.save()
        }
        engine.onProgress = { [weak self] fraction in self?.stage = .uploading(fraction) }
        engine.onPendingChanged = { [weak self] count in self?.pendingUploadCount = count }
        return engine
    }()

    func restoreBackgroundUploads() async { await backgroundUploader.restore() }

    func handleBackgroundUploadEvents(completion: @escaping () -> Void) {
        backgroundUploader.backgroundCompletionHandler = completion
        Task { await backgroundUploader.restore() }
    }
    #endif

    @ObservationIgnored private lazy var mixtapeStore = ShareUploadStore(
        directory: ledgerURL.deletingLastPathComponent().appendingPathComponent("PendingSongShares"), ledgerURL: ledgerURL)
    #if os(macOS)
    @ObservationIgnored private lazy var mixtapeUploader = MixtapeUploadCoordinator(store: mixtapeStore, onLedgerChanged: { [weak self] ledger in self?.ledger = ledger })
    #endif

    private let ledgerURL: URL
    /// A test's fixed server; nil reads the setting each time, so a change in Settings (or from
    /// another device) applies to the next share without a relaunch.
    private let fixedServer: URL?
    private let defaults: UserDefaults

    init(ledgerURL: URL = SongSharing.defaultLedgerURL, base: URL? = nil,
         defaults: UserDefaults = BatonStorage.defaults) {
        self.ledgerURL = ledgerURL
        fixedServer = base
        self.defaults = defaults
        ledger = ShareLedger.load(from: ledgerURL)

    }

    /// The share server this install shares through, or nil when sharing is not set up.
    var server: URL? { fixedServer ?? Self.configuredServer(defaults: defaults) }
    /// Whether sharing is set up. Every share sheet and agent tool asks this first.
    var isSetUp: Bool { server != nil }

    /// The share server from Settings, Sharing. A DEBUG probe instance may name a throwaway
    /// loopback service instead (`probeBase`); a Release build reads only the setting.
    nonisolated static func configuredServer(defaults: UserDefaults = BatonStorage.defaults) -> URL? {
        #if DEBUG
        if let probe = probeBase(isProbe: BatonStorage.isProbe, environment: ProcessInfo.processInfo.environment) {
            return probe
        }
        #endif
        return ShareServer.address(defaults.string(forKey: serverKey) ?? "")
    }

    /// A development probe's loopback share service, or nil. Never read in Release.
    nonisolated static func probeBase(isProbe: Bool, environment: [String: String]) -> URL? {
        guard isProbe, let raw = environment["baton.share.baseURL"],
              let url = URL(string: raw), url.scheme == "http",
              let host = url.host, ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/"
        else { return nil }
        return url
    }

    /// Stores what a typed address names, or clears the setting for an empty one. False, and
    /// nothing stored, for an address that is not an HTTPS origin.
    @discardableResult
    static func setServer(_ text: String, defaults: UserDefaults = BatonStorage.defaults) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { defaults.removeObject(forKey: serverKey); return true }
        guard let address = ShareServer.address(trimmed) else { return false }
        defaults.set(address.absoluteString, forKey: serverKey)
        return true
    }

    /// The server a received link is fetched from: its own, or for a `baton://` link (which
    /// names none) the user's share server. Nil when neither exists.
    nonisolated static func receiveBase(for invitation: ShareInvitation) -> URL? {
        invitation.origin ?? configuredServer()
    }

    /// `Application Support/Baton/SongShares.json`, beside the app's other stores, or in a
    /// probe instance's own directory (`BatonStorage`), so a probe never touches the owner's links.
    nonisolated static var defaultLedgerURL: URL {
        BatonStorage.supportDirectory().appendingPathComponent("SongShares.json")
    }

    /// Whether the first-share disclosure has been seen and a share sent, in the same defaults
    /// store `@AppStorage` reads in every scene (`BatonStorage.defaults`).
    static var hasSharedBefore: Bool { BatonStorage.defaults.bool(forKey: disclosureKey) }

    /// Both agent surfaces use the composer's options and one expiry contract.
    static func toolOptions(_ args: [String: Any], from: String) throws -> Options {
        // A recipient labels only the local handoff; validate before resolving or uploading.
        _ = try ShareToolHandoff.recipient(from: args)
        let days = (args["expires_days"] as? Int)
            ?? (args["expires_days"] as? String).flatMap(Int.init) ?? 7
        guard [1, 7, 30].contains(days) else {
            throw SongShareError.other("expires_days must be 1, 7 or 30.")
        }
        return Options(note: args["note"] as? String ?? "", from: from,
                       expiresInSeconds: days * 86400,
                       showsDetails: !((args["hide_details"] as? Bool) ?? false))
    }

    // MARK: - Options and progress

    struct Options: Equatable, Sendable {
        var note = ""
        var from = ""
        var expiresInSeconds = ShareLimits.standard.defaultExpirySeconds
        /// Off encrypts the title, artist, artwork and note too; link previews then say only
        /// that someone sent a song.
        var showsDetails = true
        /// Per-share opt-in from the composer. Past sharing is not preservation consent.
        var reviewPreservation = false
        /// A whole-book link: how many listeners it admits (nil: the service's default).
        var listeners: Int?
        /// A whole-book link: include each chapter's read-along text. Off unless chosen.
        var includesReadAlongText = false
    }

    enum Stage: Equatable, Sendable {
        case fetching
        case preparing
        /// A whole book, sealed chapter by chapter: done of total.
        case sealing(Int, Int)
        /// An album or playlist, fetched and sealed song by song: done of total.
        case collecting(Int, Int)
        case uploading(Double)

        var label: String {
            switch self {
            case .fetching: "Getting the song from your music server…"
            case .preparing: "Encrypting…"
            case let .sealing(done, total): "Encrypting chapter \(min(total, done + 1)) of \(total)…"
            case let .collecting(done, total): "Getting and encrypting song \(min(total, done + 1)) of \(total)…"
            case .uploading: "Uploading…"
            }
        }
    }

    // MARK: - Sharing

    /// Shares one song and returns the record with its link. Every failure that never reached
    /// the service is queued and reported with the next create (`recentFailures`), which is how
    /// failures are counted without a telemetry call of their own.
    func share(_ song: NavidromeSong, options: Options, coverArtURL: URL?,
               onBackgroundUploadHandOff: (@MainActor () -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        // No share server, no request: not the config, not App Attest, not the install secret.
        guard isSetUp else { throw SongShareError.notSetUp }
        do {
            let record = try await perform(song, options: options, coverArtURL: coverArtURL,
                                           onBackgroundUploadHandOff: onBackgroundUploadHandOff)
            BatonStorage.defaults.set(true, forKey: Self.disclosureKey)
            return record
        } catch let error as SongShareError {
            if let reason = error.reportReason { note(reason) }
            throw error
        } catch let failure as ShareClient.Failure {
            if case .transport = failure { note("network") }
            throw SongShareError(failure)
        } catch {
            #if os(iOS)
            if let failure = error as? BackgroundShareUploadEngine.Failure {
                throw SongShareError.other(failure.errorDescription ?? "Sharing did not finish.")
            }
            #endif
            note("other")
            throw SongShareError.other(error.localizedDescription)
        }
    }

    private func perform(_ song: NavidromeSong, options: Options, coverArtURL: URL?,
                         onBackgroundUploadHandOff: (@MainActor () -> Void)?) async throws -> ShareLedger.Record {
        guard !song.isLocalOnly else { throw SongShareError.notOnServer }
        let duration = song.duration ?? 0
        guard duration > 0 else { throw SongShareError.unknownLength }
        guard duration <= ShareLimits.standard.maxDurationSeconds else { throw SongShareError.tooLong }
        let shareClient = try client()

        // Asked when the composer acts, never in the background: the kill switch and the limits.
        let config = try await shareClient.config()
        guard config.enabled else { throw SongShareError.paused }

        stage = .fetching
        let file = try await fetchAudio(song)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let audio = try Data(contentsOf: file)
        guard ShareCrypto.sealedLength(plaintextLength: audio.count) <= config.maxAudioBytes else {
            throw SongShareError.tooLarge
        }

        stage = .preparing
        let peaks = await WaveformExtractor.bars(forSongID: "share-\(song.id)", url: file, count: 200)
            .map { SharePresentation.peaks($0, count: 200) } ?? []
        let artwork = await Self.artworkBytes(coverArtURL)
        let image = artwork.flatMap(Self.platformImage)
        let accent = image.map { Self.hex(ArtworkColorExtractor.palette(from: $0).uiAccent) }
        let from = options.from.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata = ShareMetadata(
            title: song.title, artist: song.displayArtistName ?? "", album: song.album ?? "",
            durationSeconds: duration, from: from, note: options.note, accent: accent, peaks: peaks,
            recordingID: song.musicBrainzID.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() })
        let card = options.showsDetails
            ? Self.renderCard(title: song.title, artist: metadata.artist, from: from, artwork: image,
                              accent: accent.flatMap(Self.color) ?? .batonOrange)
            : nil

        let client = ShareClientInfo(platform: Self.platform, appVersion: Self.appVersion)
        let failures = ledger.pendingFailures
        let isPrivate = !options.showsDetails
        let expires = options.expiresInSeconds
        let cap = config.defaultPlayCap
        let reviewConsent = options.reviewPreservation ? CreateShareRequest.reviewConsentVersion : nil
        // Sealing a 10 MB song is real work; keep it off the main actor.
        let prepared = try await Task.detached(priority: .userInitiated) {
            try PreparedShare.make(audio: audio, metadata: metadata, isPrivate: isPrivate,
                                   expiresInSeconds: expires, playCap: cap, client: client,
                                   artwork: artwork, card: card, recentFailures: failures,
                                   reviewPreservationConsent: reviewConsent)
        }.value

        #if os(iOS)
        // Only ciphertext survives suspension. The preparation MP3 is no longer
        // needed once sealing is complete, even while the background task runs.
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        #endif
        return try await upload(prepared, client: shareClient, config: config, songID: song.id, title: song.title,
                                artist: metadata.artist, onBackgroundUploadHandOff: onBackgroundUploadHandOff)
    }

    /// Sends a sealed song and records its link: in the background session on the iPhone, in
    /// the foreground on the Mac. Songs and single book chapters both end here.
    private func upload(_ prepared: PreparedShare, client shareClient: ShareClient, config: ShareConfig,
                        songID: String, title: String, artist: String,
                        onBackgroundUploadHandOff: (@MainActor () -> Void)?) async throws -> ShareLedger.Record {
        stage = .uploading(0)
        #if os(iOS)
        return try await backgroundUploader.enqueue(prepared, client: shareClient, songID: songID,
                                                     title: title, artist: artist, attestationPolicy: config.appAttest,
                                                     onHandOff: onBackgroundUploadHandOff)
        #else
        let (link, summary) = try await shareClient.share(prepared) { fraction in
            Task { @MainActor in self.stage = .uploading(fraction) }
        }
        _ = ledger.takeFailures()
        let record = ShareLedger.Record(
            id: summary.id, link: link.absoluteString, songID: songID, title: title,
            artist: artist, isPrivate: prepared.request.preview == nil, createdAt: Date(),
            expiresAt: ShareDate.date(summary.expiresAt) ?? Date() + TimeInterval(prepared.request.expiresInSeconds), summary: summary)
        ledger.add(record)
        save()
        return record
        #endif
    }

    func shareMixtape(_ songs: [NavidromeSong], title: String, options: Options,
                      onBackgroundUploadHandOff: (@MainActor () -> Void)? = nil,
                      onStaged: (@MainActor (UUID) -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        guard isSetUp else { throw SongShareError.notSetUp }
        guard (2...12).contains(songs.count), Set(songs.map(\.id)).count == songs.count,
              songs.allSatisfy({ !$0.isLocalOnly && ($0.duration ?? 0) > 0 }) else {
            throw SongShareError.other("Choose 2 to 12 server tracks, up to 20 minutes in total.")
        }
        var remainingSeconds = ShareLimits.standard.maxDurationSeconds
        for song in songs {
            guard let seconds = song.duration, seconds <= remainingSeconds else {
                throw SongShareError.other("Choose 2 to 12 server tracks, up to 20 minutes in total.")
            }
            remainingSeconds -= seconds
        }
        let client = try client(), config = try await client.mixtapeConfiguration()
        guard config.enabled, config.mixtapes == 1 else { throw SongShareError.other("Mixtape sharing is not available on this service.") }
        var inputs = [PreparedMixtape.Input](), bytes = 0
        for song in songs {
            stage = .fetching
            let file = try await fetchAudio(song)
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            let data = try Data(contentsOf: file)
            let sealedBytes = ShareCrypto.sealedLength(plaintextLength: data.count)
            guard sealedBytes <= config.maxAudioBytes - bytes else { throw SongShareError.tooLarge }
            bytes += sealedBytes
            let peaks = await WaveformExtractor.bars(forSongID: "share-mixtape-\(song.id)", url: file, count: 200)
                .map { SharePresentation.peaks($0, count: 200) } ?? []
            inputs.append(.init(audio: data, metadata: .init(title: song.title, artist: song.displayArtistName ?? "",
                album: song.album ?? "", durationSeconds: song.duration!, from: options.from, note: options.note, peaks: peaks,
                recordingID: song.musicBrainzID.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() })))
        }
        stage = .preparing
        let preview: MixtapePreview? = options.showsDetails ? .init(title: title, from: options.from, note: options.note) : nil
        let consent = options.reviewPreservation ? CreateShareRequest.reviewConsentVersion : nil
        let frozenInputs = inputs
        let clientInfo = ShareClientInfo(platform: Self.platform, appVersion: Self.appVersion)
        let prepared = try await Task.detached(priority: .userInitiated) {
            try PreparedMixtape.make(tracks: frozenInputs, title: title, preview: preview, expiresInSeconds: options.expiresInSeconds,
                playCap: config.defaultPlayCap, client: clientInfo, reviewPreservationConsent: consent)
        }.value
        inputs.removeAll() // Only ciphertext remains in the durable upload ticket.
        let record = try await upload(prepared, client: client, config: config, songIDs: songs.map(\.id),
                                      onBackgroundUploadHandOff: onBackgroundUploadHandOff, onStaged: onStaged)
        BatonStorage.defaults.set(true, forKey: Self.disclosureKey)
        return record
    }

    /// Stages a sealed mixtape as a protected upload ticket and sends it: the background session
    /// on the iPhone, the foreground coordinator on the Mac. Mixtapes and book chapters both end here.
    private func upload(_ prepared: PreparedMixtape, client: ShareClient, config: ShareConfig, songIDs: [String],
                        onBackgroundUploadHandOff: (@MainActor () -> Void)?,
                        onStaged: (@MainActor (UUID) -> Void)?) async throws -> ShareLedger.Record {
        stage = .uploading(0)
        #if os(iOS)
        return try await backgroundUploader.enqueue(prepared, client: client, songIDs: songIDs,
            attestationPolicy: config.appAttest, onHandOff: onBackgroundUploadHandOff, onStaged: onStaged)
        #else
        let job = try mixtapeStore.stage(prepared, base: client.base, songIDs: songIDs)
        onStaged?(job.id)
        let record = try await mixtapeUploader.resume(job.id, client: client) { fraction in
            Task { @MainActor in self.stage = .uploading(fraction) }
        }
        ledger = ShareLedger.load(from: ledgerURL)
        return record
        #endif
    }

    /// Shares chapters of a book (`specs/book-sharing.md`, Phase 1): one chapter
    /// as a song link, two to twelve as a mixtape, within the limits the service advertises. The
    /// audio is the chapters' own files on this device, so nothing is fetched, and no text
    /// leaves it: titles travel only as the link's metadata, encrypted when previews are off.
    func shareBook(_ book: BookShareDraft, chapters selected: [BookShareDraft.Chapter], options: Options,
                   onBackgroundUploadHandOff: (@MainActor () -> Void)? = nil,
                   onStaged: (@MainActor (UUID) -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        guard isSetUp else { throw SongShareError.notSetUp }
        do {
            let record = try await performBook(book, chapters: selected, options: options,
                                               onBackgroundUploadHandOff: onBackgroundUploadHandOff, onStaged: onStaged)
            BatonStorage.defaults.set(true, forKey: Self.disclosureKey)
            return record
        } catch let error as SongShareError {
            if let reason = error.reportReason { note(reason) }
            throw error
        } catch let failure as ShareClient.Failure {
            if case .transport = failure { note("network") }
            throw SongShareError(failure)
        } catch {
            #if os(iOS)
            if let failure = error as? BackgroundShareUploadEngine.Failure {
                throw SongShareError.other(failure.errorDescription ?? "Sharing did not finish.")
            }
            #endif
            note("other")
            throw SongShareError.other(error.localizedDescription)
        }
    }

    private func performBook(_ book: BookShareDraft, chapters selected: [BookShareDraft.Chapter], options: Options,
                             onBackgroundUploadHandOff: (@MainActor () -> Void)?,
                             onStaged: (@MainActor (UUID) -> Void)?) async throws -> ShareLedger.Record {
        let shareClient = try client()
        // Asked when the composer acts, never in the background: the kill switch and the limits.
        let config = try await shareClient.mixtapeConfiguration()
        guard config.enabled else { throw SongShareError.paused }

        stage = .preparing
        let planned = try selected.map { chapter in
            guard let bytes = (try? FileManager.default.attributesOfItem(atPath: chapter.url.path))?[.size] as? Int else {
                throw SongShareError.other("A chapter's audio is no longer on this device. Get it back, then share again.")
            }
            return ShareBookPlan.Chapter(index: chapter.index, title: chapter.title,
                                         durationSeconds: chapter.durationSeconds, bytes: bytes)
        }
        let container: ShareBookPlan.Container
        switch ShareBookPlan.check(planned, limits: .init(config: config)) {
        case let .success(kind): container = kind
        case let .failure(refusal): throw SongShareError.other(refusal.message)
        }

        let credits = ShareBookPlan.credits(book: book.title, author: book.author)
        let from = options.from.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientInfo = ShareClientInfo(platform: Self.platform, appVersion: Self.appVersion)
        let reviewConsent = options.reviewPreservation ? CreateShareRequest.reviewConsentVersion : nil
        let expires = options.expiresInSeconds
        let cap = config.defaultPlayCap
        func peaks(_ chapter: BookShareDraft.Chapter) async -> [Int] {
            await WaveformExtractor.bars(forSongID: "share-book-\(chapter.url.lastPathComponent)", url: chapter.url, count: 200)
                .map { SharePresentation.peaks($0, count: 200) } ?? []
        }

        switch container {
        case .song:
            let chapter = selected[0]
            let title = ShareBookPlan.chapterTitle(planned[0], book: book.title, chapterCount: book.chapterCount)
            let audio = try Data(contentsOf: chapter.url)
            let artwork = book.coverURL.flatMap { Self.coverBytes(at: $0) }
            let image = artwork.flatMap(Self.platformImage)
            let accent = image.map { Self.hex(ArtworkColorExtractor.palette(from: $0).uiAccent) }
            let shape = await peaks(chapter)
            let metadata = ShareMetadata(title: title, artist: credits.artist, album: credits.album,
                                         durationSeconds: planned[0].wireSeconds, from: from, note: options.note,
                                         accent: accent, peaks: shape)
            let card = options.showsDetails
                ? Self.renderCard(title: title, artist: credits.artist, from: from, artwork: image,
                                  accent: accent.flatMap(Self.color) ?? .batonOrange)
                : nil
            let failures = ledger.pendingFailures
            let isPrivate = !options.showsDetails
            let prepared = try await Task.detached(priority: .userInitiated) {
                try PreparedShare.make(audio: audio, metadata: metadata, isPrivate: isPrivate,
                                       expiresInSeconds: expires, playCap: cap, client: clientInfo,
                                       artwork: artwork, card: card, recentFailures: failures,
                                       reviewPreservationConsent: reviewConsent)
            }.value
            return try await upload(prepared, client: shareClient, config: config, songID: chapter.songID, title: title,
                                    artist: credits.artist, onBackgroundUploadHandOff: onBackgroundUploadHandOff)
        case .mixtape:
            var inputs = [PreparedMixtape.Input]()
            for (chapter, plan) in zip(selected, planned) {
                stage = .preparing
                let audio = try Data(contentsOf: chapter.url)
                let shape = await peaks(chapter)
                inputs.append(.init(audio: audio, metadata: .init(
                    title: ShareBookPlan.chapterTitle(plan, book: book.title, chapterCount: book.chapterCount),
                    artist: credits.artist, album: credits.album, durationSeconds: plan.wireSeconds,
                    from: from, note: options.note, peaks: shape)))
            }
            let title = ShareBookPlan.title(book: book.title, selected: planned, chapterCount: book.chapterCount)
            let preview: MixtapePreview? = options.showsDetails ? .init(title: title, from: from, note: options.note) : nil
            let frozenInputs = inputs
            let prepared = try await Task.detached(priority: .userInitiated) {
                try PreparedMixtape.make(tracks: frozenInputs, title: title, preview: preview, expiresInSeconds: expires,
                                         playCap: cap, client: clientInfo, reviewPreservationConsent: reviewConsent)
            }.value
            inputs.removeAll() // Only ciphertext remains in the durable upload ticket.
            return try await upload(prepared, client: shareClient, config: config, songIDs: selected.map(\.songID),
                                    onBackgroundUploadHandOff: onBackgroundUploadHandOff, onStaged: onStaged)
        }
    }

    /// A book's cover as the song page's artwork: JPEG or PNG within the art limit, as it is.
    /// Anything else is left off rather than re-encoded; the page has a placeholder.
    nonisolated static func coverBytes(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url), data.count <= ShareLimits.standard.maxArtBytes else { return nil }
        let head = [UInt8](data.prefix(8))
        let isJPEG = head.starts(with: [0xFF, 0xD8, 0xFF])
        let isPNG = head.starts(with: [0x89, 0x50, 0x4E, 0x47])
        return isJPEG || isPNG ? data : nil
    }

    func resumeMixtapeUpload(_ id: UUID, onBackgroundUploadHandOff: (@MainActor () -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        stage = .uploading(0)
        #if os(iOS)
        let record = try await backgroundUploader.resumeMixtape(id, onHandOff: onBackgroundUploadHandOff)
        #else
        let record = try await mixtapeUploader.resume(id, client: client())
        ledger = ShareLedger.load(from: ledgerURL)
        #endif
        BatonStorage.defaults.set(true, forKey: Self.disclosureKey)
        return record
    }

    /// Explicit foreground retry on Mac; iPhone delegates the same protected tickets
    /// to its stable background session at launch/foreground.
    func resumeMixtapeUploads() async throws {
        #if os(iOS)
        let unreadable = try mixtapeStore.load().retained // Preserved, and reported after the others resume.
        await backgroundUploader.restore()
        if !unreadable.isEmpty { throw URLError(.cannotDecodeContentData) }
        #else
        let client = try client(), loaded = try mixtapeStore.load()
        var interrupted = !loaded.retained.isEmpty
        for job in loaded.jobs where job.isMixtape {
            do { _ = try await mixtapeUploader.resume(job.id, client: client) }
            catch { interrupted = true }
        }
        ledger = ShareLedger.load(from: ledgerURL)
        if interrupted { throw SongShareError.other("Some protected mixtape uploads could not resume. Their drafts are kept; try again when sharing is available.") }
        #endif
    }

    // MARK: - Whole-book links (`/b/`, Phase 2)

    /// A whole-book link staged on this device that has not finished uploading.
    struct PendingBook: Identifiable, Equatable {
        let directory: URL
        let title: String
        /// An album or playlist link; nil for a book.
        var kind: ShareCollectionKind? = nil
        var id: URL { directory }
        /// "Book", "Album" or "Playlist", for the unfinished link's row.
        var noun: String { kind.map(SongSharing.noun) ?? "Book" }
    }

    /// "Album" or "Playlist".
    nonisolated static func noun(_ kind: ShareCollectionKind) -> String { kind == .album ? "Album" : "Playlist" }

    /// `Application Support/Baton/PendingBookShares/<uuid>/`: one folder per whole-book link in
    /// progress, holding its sealed chapters, key and exact request (`PreparedBookShare`). Kept until
    /// the link is recorded or the sharer discards it, so a retry is always the same link.
    private var bookStagingRoot: URL {
        ledgerURL.deletingLastPathComponent().appendingPathComponent("PendingBookShares", isDirectory: true)
    }

    #if os(iOS)
    @ObservationIgnored private lazy var bookAttest = SongShareAppAttest(
        directory: ledgerURL.deletingLastPathComponent().appendingPathComponent("SongShareAttestKeys"))
    #endif

    /// Shares a whole book as one `/b/` link (`specs/book-sharing.md`, Phase 2): every chapter on
    /// this device, sealed to disk one at a time, then uploaded one at a time. Offered only when
    /// the service advertises `books: 1`. The book's text goes only when the sharer turned on
    /// "Include the text for read-along", sealed under its own key. `onStaged` hands the composer
    /// the staged folder once it exists, so a failed upload retries the same link.
    func shareWholeBook(_ book: BookShareDraft, options: Options,
                        onStaged: (@MainActor (URL) -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        guard isSetUp else { throw SongShareError.notSetUp }
        return try await reportingBookFailures {
            try await self.performWholeBook(book, options: options, onStaged: onStaged)
        }
    }

    /// Continues a staged whole-book link: the same key, request and link.
    func resumeBookUpload(_ directory: URL) async throws -> ShareLedger.Record {
        defer { stage = nil }
        return try await reportingBookFailures { try await self.uploadBook(directory) }
    }

    /// Retries every staged whole-book, album and playlist link, from Shared Links.
    func resumeBookUploads() async throws {
        loadPendingBooks()
        var interrupted = false
        for pending in pendingBooks {
            do { _ = try await resumeBookUpload(pending.directory) } catch { interrupted = true }
        }
        loadPendingBooks()
        if interrupted {
            throw SongShareError.other("Some links could not finish uploading. Their encrypted copies are kept on this device; try again when sharing is available.")
        }
    }

    /// Deletes a staged whole-book link's encrypted copy from this device. A link the service
    /// already made but never finished ends by itself, unplayed.
    func discardBookUpload(_ directory: URL) {
        guard directory.deletingLastPathComponent().standardizedFileURL == bookStagingRoot.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: directory)
        loadPendingBooks()
    }

    /// Whether this device has any whole-book link, finished or not.
    var hasBookLinks: Bool { !pendingBooks.isEmpty || ledger.records.contains { $0.containerKind == .book } }

    /// The folder a whole book is being sealed into right now: never an orphan, whatever its age.
    @ObservationIgnored private var sealingDirectory: URL?

    /// Staging folders a seal left without a ticket (the app was quit or killed midway): up to a
    /// whole book of ciphertext no retry can use, because the key and request were never written.
    /// Only UUID-named folders directly in `root`, with no `book.json`, not `active`, and untouched
    /// for `age` (the folder and everything in it). Anything with a ticket is a link that can still
    /// be finished, and is kept.
    nonisolated static func orphanedBookStaging(in root: URL, active: URL?, now: Date = Date(),
                                                olderThan age: TimeInterval = 3600) -> [URL] {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return [] }
        let activePath = active?.standardizedFileURL.path
        return folders.filter { folder in
            guard UUID(uuidString: folder.lastPathComponent) != nil, folder.standardizedFileURL.path != activePath,
                  let values = try? folder.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                  values.isSymbolicLink != true,
                  !manager.fileExists(atPath: folder.appendingPathComponent(PreparedBookShare.ticketName).path) else { return false }
            var latest = values.contentModificationDate ?? .distantFuture
            for file in (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                latest = max(latest, (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture)
            }
            return now.timeIntervalSince(latest) > age
        }
    }

    func loadPendingBooks() {
        for orphan in Self.orphanedBookStaging(in: bookStagingRoot, active: sealingDirectory) {
            try? FileManager.default.removeItem(at: orphan)
        }
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: bookStagingRoot, includingPropertiesForKeys: [.creationDateKey])) ?? []
        pendingBooks = folders.compactMap { folder -> (PendingBook, Date)? in
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  manager.fileExists(atPath: folder.appendingPathComponent(PreparedBookShare.ticketName).path) else { return nil }
            let manifest = (try? PreparedBookShare.load(from: folder))?.manifest
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            return (PendingBook(directory: folder, title: manifest?.title ?? "A book", kind: manifest?.kind), created)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    private func reportingBookFailures(collection: Bool = false,
                                       _ work: () async throws -> ShareLedger.Record) async throws -> ShareLedger.Record {
        do {
            let record = try await work()
            BatonStorage.defaults.set(true, forKey: Self.disclosureKey)
            return record
        } catch let error as SongShareError {
            if let reason = error.reportReason { note(reason) }
            throw error
        } catch let failure as PreparedBookShare.Failure {
            let error = collection ? SongShareError.collection(failure) : SongShareError.book(failure)
            if let reason = error.reportReason { note(reason) }
            throw error
        } catch let failure as ShareClient.Failure {
            if case .transport = failure { note("network") }
            throw SongShareError(failure)
        } catch {
            note("other")
            throw SongShareError.other(error.localizedDescription)
        }
    }

    private func performWholeBook(_ book: BookShareDraft, options: Options,
                                  onStaged: (@MainActor (URL) -> Void)?) async throws -> ShareLedger.Record {
        let shareClient = try client()
        // Asked when the composer acts: the kill switch, the advertisement and the caps.
        let config = try await shareClient.bookConfiguration()
        guard config.enabled else { throw SongShareError.paused }
        guard config.books == 1, let limits = config.book else {
            throw SongShareError.other("Book links aren't available on the share service yet.")
        }
        if case let .failure(refusal) = book.wholeBookCheck(limits) { throw SongShareError.other(refusal.message) }
        guard config.expiryChoices.contains(options.expiresInSeconds) else {
            throw SongShareError.other("Choose how long the link lasts.")
        }

        stage = .preparing
        var inputs = [PreparedBookShare.Chapter]()
        for chapter in book.chapters {
            let text = options.includesReadAlongText ? BookShareDraft.readAlongText(await book.timing?(chapter.index)) : nil
            inputs.append(.init(audio: chapter.url, title: ShareBookPlan.wholeBookChapterTitle(chapter.plan),
                                durationSeconds: chapter.plan.wireSeconds, text: text))
        }
        let title = ShareBookPlan.bookTitle(book.title)
        let author = ShareBookPlan.credits(book: book.title, author: book.author).artist
        let from = String(options.from.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ShareLimits.maxFromLength))
        let note = options.note
        let preview = options.showsDetails ? BookPreview(title: title, author: author, from: from, note: note) : nil
        let listeners = min(max(1, options.listeners ?? limits.defaultListeners), limits.maxListeners)
        let consent = options.reviewPreservation ? CreateShareRequest.reviewConsentVersion : nil
        let clientInfo = ShareClientInfo(platform: Self.platform, appVersion: Self.appVersion)
        let expires = options.expiresInSeconds
        let directory = bookStagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let frozen = inputs
        stage = .sealing(0, frozen.count)
        sealingDirectory = directory
        defer { sealingDirectory = nil }
        // Sealing a whole book is minutes of work; keep it off the main actor.
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try PreparedBookShare.make(chapters: frozen, title: title, author: author, from: from, note: note, preview: preview,
                                           expiresInSeconds: expires, listenerCap: listeners, client: clientInfo,
                                           reviewPreservationConsent: consent, limits: limits, directory: directory) { done, total in
                    Task { @MainActor in self.stage = .sealing(done, total) }
                }
            }.value
        } catch {
            // Nothing was staged (make removes what it wrote); the fresh folder is this attempt's own.
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        loadPendingBooks()
        onStaged?(directory)
        return try await uploadBook(directory, client: shareClient, config: config)
    }

    /// Uploads a staged book and records its link: create (or the same create again), every blob
    /// not yet acknowledged, finalize. On the iPhone this runs in the foreground, with the few
    /// minutes of background time the system grants if the app is left mid-upload.
    private func uploadBook(_ directory: URL, client givenClient: ShareClient? = nil,
                            config givenConfig: ShareConfig? = nil) async throws -> ShareLedger.Record {
        let shareClient = try givenClient ?? client()
        let prepared = try PreparedBookShare.load(from: directory)
        stage = .uploading(0)
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Upload book share", expirationHandler: nil)
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        #endif
        // App Attest, where the service asks for it (the iPhone): a proof for the create, and a fresh
        // one if a retry comes after the first proof's challenge has lapsed (`ShareClient.shareBook`).
        #if os(iOS)
        var attest: ShareClient.BookAttestation?
        if prepared.created == nil {
            var config = givenConfig
            if config == nil { config = try await shareClient.bookConfiguration() }
            if let policy = config?.appAttest {
                let attester = bookAttest
                attest = { @MainActor body, proofRequestID in
                    try await attester.proof(client: shareClient, policy: policy, body: body,
                                             requestID: proofRequestID, path: "/v1/share/books")
                }
            }
        }
        #else
        let attest: ShareClient.BookAttestation? = nil
        #endif
        let result: (link: URL, summary: BookSummary)
        do {
            result = try await shareClient.shareBook(prepared, attest: attest) { fraction in
                Task { @MainActor in self.stage = .uploading(fraction) }
            }
        } catch let ShareClient.Failure.service(_, code, _) where code == "expired" {
            // The service ended this link before it was finished: nothing can resume it.
            try? prepared.remove()
            loadPendingBooks()
            if let kind = prepared.manifest.kind {
                let noun = Self.noun(kind).lowercased()
                throw SongShareError.other("This \(noun)'s upload took too long and its link has ended. Share the \(noun) again to make a new link.")
            }
            throw SongShareError.other("This book's upload took too long and its link has ended. Share the book again to make a new link.")
        }
        _ = ledger.takeFailures()
        let manifest = prepared.manifest
        let record = ShareLedger.Record(
            id: result.summary.share.id, link: result.link.absoluteString, songID: "", title: manifest.title,
            artist: manifest.author, isPrivate: prepared.request.preview == nil, createdAt: Date(),
            expiresAt: ShareDate.date(result.summary.share.expiresAt) ?? Date() + TimeInterval(prepared.request.expiresInSeconds),
            summary: result.summary.share, kind: .book, bookSummary: result.summary, collection: manifest.kind)
        // The staging folder holds the only other copy of this link's key. Removed only once the
        // ledger has it on disk: a failed save (a full disk, a locked file) used to lose the key
        // with the folder. Kept, the book stays listed as unfinished and its key is not lost (C-8).
        if addSaved(record) { try? prepared.remove() }
        loadPendingBooks()
        return record
    }

    // MARK: - Album and playlist links (`/b/`, specs/collection-sharing.md)

    /// A song as the collection planner sees it: its length, whether it is on the server, and the
    /// most the song and mixtape paths could fetch for it.
    nonisolated static func collectionTrack(_ song: NavidromeSong) -> ShareCollectionPlan.Track {
        let seconds = song.duration ?? 0
        return .init(id: song.id, title: song.title, seconds: song.duration, onServer: !song.isLocalOnly,
                     mp3Bytes: ShareCollectionPlan.mp3Bytes(seconds: seconds, suffix: song.suffix, bitRate: song.bitRate,
                                                            size: song.size))
    }

    /// Where one collection track's audio comes from, decided on the main actor before sealing starts.
    enum TrackSource: Sendable {
        /// From the music server: AAC asked for first, MP3 if the device cannot read the answer, and
        /// the offline download, if there is one, when the server cannot be reached.
        case server(aac: URL, mp3: URL, headers: [String: String], download: URL?, title: String)
        /// A file that is only on this device.
        case file(URL, title: String)
    }

    /// Shares an album or a playlist (or picked songs, as a playlist) as one `/b/` link: each
    /// track fetched as AAC or converted on the device, sealed and its plaintext deleted before the
    /// next, then uploaded as a book is, with the same retry, App Attest and Unfinished links rules.
    /// Offered only when the service advertises collections. `cover` is the JPEG to carry, if any.
    func shareCollection(kind: ShareCollectionKind, title: String, artist: String, songs: [NavidromeSong], cover: Data?,
                         options: Options, onStaged: (@MainActor (URL) -> Void)? = nil) async throws -> ShareLedger.Record {
        defer { stage = nil }
        guard isSetUp else { throw SongShareError.notSetUp }
        return try await reportingBookFailures(collection: true) {
            try await self.performCollection(kind: kind, title: title, artist: artist, songs: songs, cover: cover,
                                             options: options, onStaged: onStaged)
        }
    }

    private func performCollection(kind: ShareCollectionKind, title: String, artist: String, songs: [NavidromeSong], cover: Data?,
                                   options: Options, onStaged: (@MainActor (URL) -> Void)?) async throws -> ShareLedger.Record {
        let shareClient = try client()
        // Asked when the composer acts: the kill switch, the advertisement and the caps.
        let config = try await shareClient.bookConfiguration()
        guard config.enabled else { throw SongShareError.paused }
        guard let limits = ShareCollectionPlan.Service(config: config, kind: kind).collection else {
            throw SongShareError.other("\(Self.noun(kind)) links aren't available on the share service yet.")
        }
        guard config.expiryChoices.contains(options.expiresInSeconds) else {
            throw SongShareError.other("Choose how long the link lasts.")
        }
        let plan: ShareCollectionPlan.Collection
        switch ShareCollectionPlan.collection(songs.map(Self.collectionTrack), kind: kind, limits: limits) {
        case let .success(fits): plan = fits
        case let .failure(refusal): throw SongShareError.other(refusal.message)
        }
        let sources = try songs.map(Self.trackSource)
        let tracks = zip(songs, plan.bitRates).enumerated().map { offset, pair in
            let (song, rate) = pair
            return PreparedBookShare.PlannedTrack(
                title: ShareCollectionPlan.wireText(song.title) ?? "Track \(offset + 1)",
                artist: ShareCollectionPlan.wireText(song.displayArtistName), album: ShareCollectionPlan.wireText(song.album),
                trackNumber: kind == .album ? song.track.flatMap { (1 ... ShareBookManifest.maxTrackNumber).contains($0) ? $0 : nil } : nil,
                estimatedSeconds: song.duration ?? 1, bitRate: rate)
        }
        let rates = plan.bitRates
        let name = ShareCollectionPlan.wireText(title) ?? (kind == .album ? "An album" : "A playlist")
        let credit = ShareCollectionPlan.wireText(artist) ?? ""
        let from = String(options.from.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ShareLimits.maxFromLength))
        let note = options.note
        let preview = options.showsDetails ? BookPreview(title: name, author: credit, from: from, note: note) : nil
        let image = cover.flatMap { data in ShareBookManifest.Cover.type(of: data).map { ShareBookManifest.Cover(type: $0, bytes: data) } }
        let listeners = min(max(1, options.listeners ?? limits.defaultListeners), limits.maxListeners)
        let consent = options.reviewPreservation ? CreateShareRequest.reviewConsentVersion : nil
        let clientInfo = ShareClientInfo(platform: Self.platform, appVersion: Self.appVersion)
        let expires = options.expiresInSeconds
        let directory = bookStagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        stage = .collecting(0, tracks.count)
        sealingDirectory = directory
        defer { sealingDirectory = nil }
        #if os(iOS)
        // Fetching and sealing an album takes minutes; leaving the app keeps the short grace the
        // system gives, as the upload does. A seal cut off here leaves a ticketless folder the sweeper removes.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Prepare album share", expirationHandler: nil)
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        #endif
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await PreparedBookShare.makeCollection(
                    kind: kind, tracks: tracks, title: name, artist: credit, from: from, note: note, cover: image, preview: preview,
                    expiresInSeconds: expires, listenerCap: listeners, client: clientInfo, reviewPreservationConsent: consent,
                    limits: limits, directory: directory,
                    produce: { index, destination in
                        try await Self.produceTrack(sources[index], bitRate: rates[index], destination: destination)
                    },
                    progress: { done, total in Task { @MainActor in self.stage = .collecting(done, total) } })
            }.value
        } catch {
            // Nothing usable was staged (makeCollection removes what it wrote); the fresh folder is this attempt's own.
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        loadPendingBooks()
        onStaged?(directory)
        return try await uploadBook(directory, client: shareClient, config: config)
    }

    /// Where a song's audio comes from: the server with this device's credentials and headers, as
    /// playback asks, or the file itself for a song that is only on this device.
    private static func trackSource(_ song: NavidromeSong) throws -> TrackSource {
        if song.isLocalOnly {
            guard let url = URL(string: song.id), url.isFileURL else { throw SongShareError.notOnServer }
            return .file(url, title: song.title)
        }
        guard let credentials = NavidromeConfig.credentials() else {
            if let download = MusicDownloadStore.shared.localURL(for: song.id) { return .file(download, title: song.title) }
            throw SongShareError.notConnected
        }
        do {
            let client = try NavidromeConfig.makeClient()
            return .server(aac: try client.streamURL(songID: song.id, maxBitRate: ShareCollectionLimits.musicBitRate / 1000, format: "aac"),
                           mp3: try client.streamURL(songID: song.id, maxBitRate: 320, format: "mp3"),
                           headers: credentials.customHeaders, download: MusicDownloadStore.shared.localURL(for: song.id),
                           title: song.title)
        } catch {
            throw SongShareError.notConnected
        }
    }

    /// One track's M4A at `destination`, at `bitRate`. The server is asked for AAC at that rate
    /// (`stream?format=aac&maxBitRate=`); an AAC answer is remuxed as it is, anything else (a server
    /// without an AAC transcoding answers with the original) is converted on the device, and an
    /// answer the device cannot read is asked for again as MP3 and converted. Every intermediate
    /// file lives beside `destination`, in the app-private staging folder, and is deleted here.
    nonisolated static func produceTrack(_ source: TrackSource, bitRate: Int, destination: URL) async throws -> Int {
        func convert(_ input: URL, title: String) async throws -> Int {
            try? FileManager.default.removeItem(at: destination)
            do { return try await ShareCollectionAudio.makeM4A(from: input, to: destination, bitRate: bitRate).seconds } catch {
                try? FileManager.default.removeItem(at: destination)
                if error is CancellationError { throw error }
                throw SongShareError.other("“\(title)” couldn't be converted to AAC on this device. Turn it off to send the rest.")
            }
        }
        switch source {
        case let .file(url, title):
            return try await convert(url, title: title)
        case let .server(aac, mp3, headers, download, title):
            let folder = destination.deletingLastPathComponent()
            let fetched: URL
            do {
                fetched = try await fetchTrack(aac, headers: headers, into: folder)
            } catch SongShareError.fetchFailed where download != nil {
                // The server can't be reached; the offline copy can still go, converted here.
                return try await convert(download!, title: title)
            }
            defer { try? FileManager.default.removeItem(at: fetched) }
            do {
                return try await convert(fetched, title: title)
            } catch let error as SongShareError {
                try? FileManager.default.removeItem(at: fetched)
                guard let again = try? await fetchTrack(mp3, headers: headers, into: folder) else { throw error }
                defer { try? FileManager.default.removeItem(at: again) }
                return try await convert(again, title: title)
            }
        }
    }

    /// Downloads one stream answer into `folder`, named by what its bytes say it is.
    private nonisolated static func fetchTrack(_ url: URL, headers: [String: String], into folder: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (downloaded, response): (URL, URLResponse)
        do { (downloaded, response) = try await URLSession.shared.download(for: request) } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw SongShareError.fetchFailed
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: downloaded)
            throw SongShareError.fetchFailed
        }
        let head = (try? FileHandle(forReadingFrom: downloaded)).flatMap { handle in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 16)
        } ?? Data()
        let file = folder.appendingPathComponent("fetched-\(UUID().uuidString).\(ShareCollectionAudio.fileExtension(contentType: http.mimeType, head: head))")
        do { try FileManager.default.moveItem(at: downloaded, to: file) } catch {
            try? FileManager.default.removeItem(at: downloaded)
            throw error
        }
        return file
    }

    /// The cover a collection link carries: an album's own cover, or a 2×2 mosaic of the first
    /// four different album covers among `songs`, as a JPEG within the manifest's cap. Nil when no
    /// cover can be had, which is fine: the page draws a placeholder.
    func collectionCover(album: Bool, songs: [NavidromeSong]) async -> Data? {
        let client = try? NavidromeConfig.makeClient()
        func url(_ song: NavidromeSong) -> URL? {
            song.artworkURL ?? client?.coverArtURL(id: song.coverArtID ?? song.albumID ?? song.id, size: 600)
        }
        if album {
            for song in songs.prefix(3) {
                guard let url = url(song), let bytes = await ArtworkCache.fetchBytes(for: url).0 else { continue }
                if let jpeg = await Task.detached(operation: { ShareCollectionCover.jpeg(bytes) }).value { return jpeg }
            }
            return nil
        }
        var seen = Set<String>(), covers = [Data]()
        for song in songs where covers.count < 4 {
            let key = song.albumID ?? song.coverArtID ?? song.album ?? song.id
            guard !seen.contains(key), let url = url(song) else { continue }
            seen.insert(key)
            if let bytes = await ArtworkCache.fetchBytes(for: url).0 { covers.append(bytes) }
        }
        let frozen = covers
        return await Task.detached { ShareCollectionCover.mosaic(frozen) }.value
    }

    /// An album's or a playlist's songs, in order, from the music server.
    func collectionSongs(_ source: CollectionShareDraft.Source) async throws -> [NavidromeSong] {
        let client: NavidromeClient
        do { client = try NavidromeConfig.makeClient() } catch { throw SongShareError.notConnected }
        switch source {
        case let .album(id): return try await client.getAlbum(id: id)
        case let .playlist(id): return try await client.getPlaylist(id: id).songs
        case .selection: return []
        }
    }

    /// The song as MP3 at 320 kbps, from the owner's own server with their credentials and any
    /// reverse-proxy headers, exactly as playback asks for it. MP3 because every browser plays
    /// it and Navidrome transcodes to it out of the box (plan §1).
    private func fetchAudio(_ song: NavidromeSong) async throws -> URL {
        guard let credentials = NavidromeConfig.credentials() else { throw SongShareError.notConnected }
        let url: URL
        do {
            url = try NavidromeConfig.makeClient().streamURL(songID: song.id, maxBitRate: 320, format: "mp3")
        } catch {
            throw SongShareError.notConnected
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        for (name, value) in credentials.customHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let (downloaded, response): (URL, URLResponse)
        do {
            (downloaded, response) = try await URLSession.shared.download(for: request)
        } catch {
            throw SongShareError.fetchFailed
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            try? FileManager.default.removeItem(at: downloaded)
            throw SongShareError.transcodeFailed
        }
        // Into a folder of its own with an .mp3 name: the waveform reader opens it with
        // AVFoundation, which goes by the extension.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("baton-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("song.mp3")
        try FileManager.default.moveItem(at: downloaded, to: file)
        return file
    }

    /// Resolve the single-song composer's artwork in one place for both apps and tools.
    nonisolated static func artworkURL(for song: NavidromeSong,
                                      resolve: (String, Int) -> URL?) -> URL? {
        song.artworkURL ?? resolve(song.coverArtID ?? song.albumID ?? song.id, 600)
    }

    /// Keep web-safe covers within the service limit; convert other decodable images or
    /// oversized originals using the same bounded encoder as collection covers.
    nonisolated static func artworkBytes(_ url: URL?) async -> Data? {
        guard let url else { return nil }
        let (data, _) = await ArtworkCache.fetchBytes(for: url)
        guard let data else { return nil }
        let head = [UInt8](data.prefix(8))
        let isJPEG = head.starts(with: [0xFF, 0xD8, 0xFF])
        let isPNG = head.starts(with: [0x89, 0x50, 0x4E, 0x47])
        if (isJPEG || isPNG), data.count <= ShareLimits.standard.maxArtBytes { return data }
        return await Task.detached(priority: .utility) {
            ShareCollectionCover.jpeg(data, maxBytes: ShareLimits.standard.maxArtBytes)
        }.value
    }

    // MARK: - Shared Links

    /// Asks each server this device's links live on about its own links (`ShareLedger.origins`),
    /// whatever share server is set now, so links made before the setting existed stay listed,
    /// counted and revocable. One server failing does not keep the others from refreshing.
    func refresh() async {
        guard !ledger.records.isEmpty else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        var failure: Error?
        for origin in ledger.origins {
            do {
                let client = try managementClient(for: origin)
                let mine = ledger.records.filter { $0.origin == origin }
                ledger.merge(try await client.list(), origin: origin)
                if mine.contains(where: { $0.containerKind == .mixtape }) {
                    ledger.mergeMixtapes(try await client.listMixtapes(), origin: origin)
                }
                if mine.contains(where: { $0.containerKind == .book }) {
                    ledger.mergeBooks(try await client.listBooks(), origin: origin)
                }
            } catch {
                failure = failure ?? error
            }
        }
        refreshError = failure.map { SongShareError($0).errorDescription ?? "Shared Links couldn't refresh." }
        save()
    }

    /// Revokes a link on the server that made it.
    func revoke(_ id: String, kind: ShareInvitation.Kind = .song) async throws {
        do {
            let client = try managementClient(for: origin(of: id, kind: kind))
            switch kind {
            case .mixtape: try await client.revokeMixtape(id)
            case .book: try await client.revokeBook(id)
            case .song: try await client.revoke(id)
            }
        } catch {
            throw SongShareError(error)
        }
        await refresh()
    }

    /// Extends a link on the server that made it.
    func extend(_ id: String, bySeconds seconds: Int = 604_800, kind: ShareInvitation.Kind = .song) async throws {
        do {
            let origin = origin(of: id, kind: kind)
            let client = try managementClient(for: origin)
            switch kind {
            case .mixtape: ledger.updateMixtape(try await client.extendMixtape(id, bySeconds: seconds), origin: origin)
            case .book: ledger.updateBook(try await client.extendBook(id, bySeconds: seconds), origin: origin)
            case .song: ledger.update(try await client.extend(id, bySeconds: seconds), origin: origin)
            }
            save()
        } catch {
            throw SongShareError(error)
        }
    }

    private func origin(of id: String, kind: ShareInvitation.Kind) -> URL? {
        ledger.records.first { $0.id == id && $0.containerKind == kind }?.origin
    }

    /// A client for a link's own server. The install secret goes back only to a server it was
    /// already used with (the link exists because it was), and is never created here.
    func managementClient(for origin: URL?) throws -> ShareClient {
        guard let base = origin ?? server, ShareServer.isUsableBase(base) else { throw SongShareError.notSetUp }
        guard let secret = NavidromeKeychain.secret(account: Self.secretAccount), !secret.isEmpty else {
            throw SongShareError.keychain
        }
        return ShareClient(base: base, secret: secret)
    }

    /// Removes an ended share from this device's list. The server keeps only counters by then.
    func forget(_ id: String, kind: ShareInvitation.Kind = .song) {
        ledger.remove(id: id, kind: kind)
        save()
    }

    // MARK: - Pieces

    /// Registration never creates an installation secret as a side effect.
    func existingClientForReactionPush() -> ShareClient? {
        guard let base = server,
              let secret = NavidromeKeychain.secret(account: Self.secretAccount), !secret.isEmpty else { return nil }
        return ShareClient(base: base, secret: secret)
    }

    /// The client for the share server, creating this install's secret on first use. Throws
    /// `notSetUp`, before any secret or request, when no share server is set: every share
    /// path, the service's config and App Attest all start here.
    func client() throws -> ShareClient {
        guard let base = server else { throw SongShareError.notSetUp }
        if let secret = NavidromeKeychain.secret(account: Self.secretAccount), !secret.isEmpty {
            return ShareClient(base: base, secret: secret)
        }
        let secret = ShareClient.newSecret()
        guard NavidromeKeychain.setSecret(secret, account: Self.secretAccount) else {
            throw SongShareError.keychain
        }
        return ShareClient(base: base, secret: secret)
    }

    private func note(_ reason: String) {
        ledger.noteFailure(reason)
        save()
    }

    private func save() { _ = saved() }

    /// Writes the ledger, and the book links beside it, where released apps never read them.
    /// True only when both reached disk.
    @discardableResult
    private func saved() -> Bool {
        do {
            try ShareUploadStore.saveLedger(ledger, to: ledgerURL)
            try ledger.saveBooks(beside: ledgerURL)
            return true
        } catch {
            return false
        }
    }

    /// Adds a finished link to the ledger and saves it. True only when the save reached disk,
    /// which is what decides whether anything else holding the link's key may be removed.
    func addSaved(_ record: ShareLedger.Record) -> Bool {
        ledger.add(record)
        return saved()
    }

    static var platform: String {
        #if os(macOS)
            "macos"
        #else
            "ios"
        #endif
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    static func platformImage(_ data: Data) -> PlatformImage? {
        PlatformImage(data: data)
    }

    static func image(_ image: PlatformImage) -> Image {
        #if canImport(AppKit)
            Image(nsImage: image)
        #else
            Image(uiImage: image)
        #endif
    }

    /// `#RRGGBB` for a colour, in sRGB.
    static func hex(_ color: Color) -> String {
        let resolved = color.resolve(in: EnvironmentValues())
        func byte(_ value: Float) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(resolved.red), byte(resolved.green), byte(resolved.blue))
    }

    static func color(_ hex: String) -> Color? {
        guard ShareText.isHexColor(hex), let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    /// The 1200×630 card used as the link preview's image (plan §2), as JPEG.
    static func renderCard(title: String, artist: String, from: String, artwork: PlatformImage?,
                           accent: Color) -> Data? {
        let renderer = ImageRenderer(content: ShareCardView(
            title: title, artist: artist, from: from, artwork: artwork.map(Self.image), accent: accent))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(width: 1200, height: 630)
        guard let cgImage = renderer.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, cgImage,
                                   [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let jpeg = data as Data
        return jpeg.count <= ShareLimits.standard.maxCardBytes ? jpeg : nil
    }
}

/// The link preview's picture: artwork on the song's colour, with who sent it.
struct ShareCardView: View {
    let title: String
    let artist: String
    let from: String
    let artwork: Image?
    let accent: Color

    var body: some View {
        ZStack {
            LinearGradient(colors: [accent.opacity(0.95), Color(red: 0.09, green: 0.075, blue: 0.063)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            HStack(spacing: 56) {
                Group {
                    if let artwork {
                        artwork.resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Color.black.opacity(0.25)
                            .overlay(Image(systemName: "music.note").font(.system(size: 160)).foregroundStyle(.white.opacity(0.7)))
                    }
                }
                .frame(width: 430, height: 430)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 30, y: 16)

                VStack(alignment: .leading, spacing: 14) {
                    Text(from.isEmpty ? "A song for you" : "\(from) sent you a song")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                    Text(title)
                        .font(.system(size: 66, weight: .semibold, design: .serif))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                        .minimumScaleFactor(0.6)
                    if !artist.isEmpty {
                        Text(artist)
                            .font(.system(size: 36))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text("Tap to listen · Baton")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color.batonOrange)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(80)
        }
        .frame(width: 1200, height: 630)
    }
}

/// Why a share did not happen, in words for the person, and the reason the next create reports.
enum SongShareError: LocalizedError, Equatable {
    case notConnected, notOnServer, unknownLength, tooLong, tooLarge, fetchFailed, transcodeFailed
    case paused, busy, rateLimited, keychain
    /// No share server is set up (Settings, Sharing). Raised before any request.
    case notSetUp
    case service(String)
    case other(String)
    /// A whole book that could not be prepared as one link.
    case book(PreparedBookShare.Failure)
    /// An album or playlist that could not be prepared as one link.
    case collection(PreparedBookShare.Failure)

    init(_ failure: ShareClient.Failure) {
        switch failure {
        case let .service(_, code, message):
            switch code {
            case "share_disabled": self = .paused
            case "busy": self = .busy
            case "rate_limited": self = .rateLimited
            case "too_large": self = .tooLarge
            default: self = .service(message)
            }
        case .transport:
            self = .other("Couldn't reach your share server. Check your connection and the address in \(ShareServerLocation.path).")
        case let .unexpected(status):
            self = .other("The share service answered unexpectedly (\(status)).")
        }
    }

    init(_ error: any Error) {
        if let error = error as? SongShareError { self = error }
        else if let failure = error as? ShareClient.Failure { self.init(failure) }
        else { self = .other(error.localizedDescription) }
    }

    var errorDescription: String? {
        switch self {
        case .notConnected: "Connect to your music server first."
        case .notOnServer: "Only songs on your music server can be shared."
        case .unknownLength: "Your music server didn't say how long this song is, so it can't be shared."
        case .tooLong: "Songs longer than 20 minutes can't be shared."
        case .tooLarge: "This song is too large to share."
        case .fetchFailed: "Couldn't get the song from your music server."
        case .transcodeFailed: "Your music server couldn't convert this song to MP3."
        case .paused: "Sharing is paused for now. Try again later."
        case .busy: "Sharing is busy right now. Try again later."
        case .rateLimited: "That's a lot of sharing for one day. Try again tomorrow."
        case .keychain: "Couldn't save this device's sharing key to the Keychain."
        case .notSetUp: "Sharing needs a share server of your own. Set one up in \(ShareServerLocation.path)."
        case let .service(message), let .other(message): message
        case let .book(failure): Self.message(failure)
        case let .collection(failure): Self.collectionMessage(failure)
        }
    }

    private static func message(_ failure: PreparedBookShare.Failure) -> String {
        switch failure {
        case .noChapters: "No chapter of this book is on this device yet."
        case let .tooManyChapters(max): "A book link holds up to \(max) chapters."
        case let .unreadable(chapter): "Chapter \(chapter)'s audio couldn't be read on this device. Get it back, then share again."
        case let .chapterTooLong(chapter): "Chapter \(chapter) is too long for a book link."
        case .tooLong: "This book is too long for one link."
        case let .chapterTooLarge(chapter): "Chapter \(chapter) is too large for a book link."
        case let .textTooLarge(chapter): "Chapter \(chapter)'s text is too long to include. Turn off Include the text for read-along to share the audio alone."
        case .bookTooLarge: "This book is too large for one link."
        case .manifestTooLarge, .requestTooLarge: "This book has too many chapter names to fit one link."
        case .directoryInUse, .damaged: "The encrypted copy of this book on this device is damaged. Share the book again to make a new link."
        }
    }

    private static func collectionMessage(_ failure: PreparedBookShare.Failure) -> String {
        switch failure {
        case .noChapters: "Pick at least one song."
        case let .tooManyChapters(max): "One link holds up to \(max) songs."
        case let .unreadable(track): "Song \(track) couldn't be read. Turn it off, or try again."
        case let .chapterTooLong(track): "Song \(track) is too long for one link."
        case .tooLong: "These songs are too long for one link."
        case let .chapterTooLarge(track): "Song \(track) came out too large for one link. Turn it off to send the rest."
        case .textTooLarge, .bookTooLarge: "These songs are too large for one link. Turn some off to send the rest."
        case .manifestTooLarge, .requestTooLarge: "These songs have too many long names to fit one link. Turn some off to send the rest."
        case .directoryInUse, .damaged: "The encrypted copy on this device is damaged. Share again to make a new link."
        }
    }

    /// The `recentFailures` reason for a failure that never reached the service, or `nil` when
    /// it did (the service counted it already) or it was never a real attempt.
    var reportReason: String? {
        switch self {
        case .fetchFailed: "network"
        case .transcodeFailed: "transcode"
        case .tooLarge, .tooLong: "too_large"
        case .keychain, .other: "other"
        case let .book(failure), let .collection(failure):
            switch failure {
            case .tooManyChapters, .chapterTooLong, .tooLong, .chapterTooLarge, .textTooLarge, .bookTooLarge,
                 .manifestTooLarge, .requestTooLarge: "too_large"
            default: "other"
            }
        case .notConnected, .notOnServer, .unknownLength, .paused, .busy, .rateLimited, .service, .notSetUp: nil
        }
    }
}
