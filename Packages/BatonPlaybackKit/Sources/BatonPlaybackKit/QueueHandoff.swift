import CryptoKit
import Foundation
import Observation
import BatonSubsonicKit
import BatonSubsonicModels

/// Cross-device continuity over the Subsonic play-queue slot: the phone saves its
/// queue when playback pauses or the app backgrounds, and on launch offers to pick
/// up whatever another Baton (usually the Mac) saved — mid-track. This is the
/// ecosystem feature no competitor has a desktop counterpart for.
@MainActor
@Observable
public final class QueueHandoff {
    /// A queue found on the server at launch, offered to the user before it's adopted.
    public struct Offer {
        public var queue: NavidromePlayQueue
        public var currentTitle: String? {
            queue.songs.first { $0.id == queue.currentID }?.title ?? queue.songs.first?.title
        }
    }

    public var offer: Offer?

    @ObservationIgnored private let controller: StreamingPlaybackController
    @ObservationIgnored private let server: Server
    @ObservationIgnored private var lastSavedSignature: String?
    /// Where the answered-snapshot digest lives. Device-local on purpose: it is not in
    /// `PreferenceSync.syncedKeys`, because declining on the Mac says nothing about the phone.
    @ObservationIgnored private let defaults: UserDefaults

    /// Digest of the last server snapshot this device answered, by Continue or by Not now.
    ///
    /// Declining used to be in-memory only, and the slot keeps holding the other device's queue
    /// until this device next pauses, so the same offer came back at every launch.
    /// A snapshot that has been answered is not offered again. A new save from the other device
    /// changes the digest and is offered normally.
    public static let answeredSnapshotKey = "baton.handoff.answeredSnapshot"

    /// Everything this type needs from the outside world, in one injectable value.
    ///
    /// It exists because handoff had no tests at all: the queue is fetched and saved
    /// through a static client built from the active server's Keychain credentials, which
    /// no test can stand up. Two findings that turn on exactly this behaviour (the Mac
    /// never asking, and the public demo being offered strangers' queues) needed a seam
    /// they could hold.
    public struct Server: Sendable {
        public var urlString: @Sendable @MainActor () -> String
        public var isConfigured: @Sendable @MainActor () -> Bool
        public var fetchQueue: @Sendable @MainActor () async -> NavidromePlayQueue?
        /// The ids, the current id, the position (ms) and the current index; true once saved.
        public var saveQueue: @Sendable @MainActor ([String], String?, Int, Int?) async -> Bool

        public init(
            urlString: @escaping @Sendable @MainActor () -> String,
            isConfigured: @escaping @Sendable @MainActor () -> Bool,
            fetchQueue: @escaping @Sendable @MainActor () async -> NavidromePlayQueue?,
            saveQueue: @escaping @Sendable @MainActor ([String], String?, Int, Int?) async -> Bool
        ) {
            self.urlString = urlString
            self.isConfigured = isConfigured
            self.fetchQueue = fetchQueue
            self.saveQueue = saveQueue
        }

        /// The real server: the active Navidrome connection.
        public static let live = Server(
            urlString: { NavidromeConfig.serverURLString },
            isConfigured: { NavidromeConfig.isConfigured },
            fetchQueue: { try? await NavidromeConfig.makeClient().getPlayQueue() },
            saveQueue: { songIDs, currentID, positionMs, currentIndex in
                do {
                    try await NavidromeConfig.makeClient().savePlayQueue(
                        songIDs: songIDs, currentID: currentID, positionMs: positionMs,
                        currentIndex: currentIndex
                    )
                    return true
                } catch {
                    return false
                }
            }
        )
    }

    public init(
        controller: StreamingPlaybackController,
        server: Server = .live,
        defaults: UserDefaults = BatonStorage.defaults
    ) {
        self.controller = controller
        self.server = server
        self.defaults = defaults
    }

    /// Identifies one saved snapshot: who saved it, what it holds, and where it stood.
    ///
    /// The play-queue response carries no save timestamp, so identity is the content. Any new
    /// save that moved the playhead, changed the current song or edited the queue differs; a
    /// byte-identical re-save of the same queue is the same offer and stays answered.
    static func snapshotDigest(_ queue: NavidromePlayQueue) -> String {
        var parts: [String] = [
            queue.changedBy?.lowercased() ?? "-",
            queue.currentID ?? "-",
            queue.positionMs.map(String.init) ?? "-",
        ]
        parts.append(contentsOf: queue.songs.map(\.id))
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func markAnswered(_ queue: NavidromePlayQueue) {
        defaults.set(Self.snapshotDigest(queue), forKey: Self.answeredSnapshotKey)
    }

    /// The `c` client name this device saves under — offers from the same name are
    /// our own snapshots and never surface (the local queue restore covers those).
    #if os(iOS)
    public static let ownClientName = "baton-ios"
    #else
    public static let ownClientName = "baton"
    #endif

    /// Whether a server URL is the public Navidrome demo, whose `demo` account is shared
    /// with the whole internet.
    ///
    /// The play-queue slot is per **account**, not per person, so on that server saving
    /// publishes your queue to strangers and an offer hands you theirs. Baton's own copy
    /// calls this cross-device continuity, which is a different promise from a shared
    /// login, and the demo is the first-run "Try the demo" target — the one server a new
    /// user is most likely to be on. Matched on host, like every other demo check, so an
    /// edited scheme, port or path is still the demo.
    public static func isSharedPublicServer(_ urlString: String) -> Bool {
        guard let host = NavidromeConfig.validatedURL(urlString)?.host?.lowercased() else { return false }
        return host == URL(string: NavidromePublicDemo.url)?.host?.lowercased()
    }

    /// Whether handoff is allowed to touch the server-side slot at all right now.
    private var mayUseServerSlot: Bool {
        server.isConfigured() && !Self.isSharedPublicServer(server.urlString())
    }

    /// Checks the server's saved queue once at launch. Only offers it when it was
    /// saved by a different client — resuming our own queue is what the local
    /// persisted snapshot already does better.
    public func checkForHandoff() async {
        guard mayUseServerSlot else { return }
        guard let saved = await server.fetchQueue(),
              !saved.songs.isEmpty,
              saved.changedBy?.lowercased() != Self.ownClientName,
              Self.snapshotDigest(saved) != defaults.string(forKey: Self.answeredSnapshotKey)
        else { return }
        offer = Offer(queue: saved)
    }

    /// Adopts the offered queue: rebuilds it in the engine and seeks to the saved spot.
    public func acceptOffer() {
        guard let queue = offer?.queue else { return }
        offer = nil
        // Adopted counts as answered: if this device quits before it next pauses, the slot
        // still holds this snapshot, and offering the queue already playing would be absurd.
        markAnswered(queue)
        let startIndex = queue.currentID.flatMap { id in queue.songs.firstIndex { $0.id == id } } ?? 0
        // The sender's order as it was playing, and this device's shuffle setting untouched:
        // the Subsonic play queue carries song ids, the current song and a position, nothing
        // about shuffle or where the queue came from.
        controller.play(queue.songs, startAt: startIndex, source: .init(label: "Continued", kind: .playlist),
                        keepingShuffleMode: true)
        if let ms = queue.positionMs, ms > 1000 {
            controller.seek(to: TimeInterval(ms) / 1000)
        }
    }

    public func declineOffer() {
        if let queue = offer?.queue { markAnswered(queue) }
        offer = nil
    }

    /// Drops a pending handoff offer.
    ///
    /// Deliberately local-only: the queue this reads lives on the *server*, under the
    /// account being disconnected from. Deleting it would reach across into state another
    /// device still uses, so teardown forgets the offer and leaves the server alone.
    public func clear() { offer = nil }

    /// Saves the current queue server-side. Called on pause and on backgrounding —
    /// not on a timer, so the server isn't hammered during normal listening.
    /// What `saveNow` did, so a caller can say so rather than assume a save.
    public enum SaveOutcome: Equatable, Sendable {
        /// Sent to the music server's queue slot.
        case sent
        /// No server, or a shared public one whose single slot belongs to everyone.
        case unavailable
        /// Nothing in the queue.
        case emptyQueue
        /// The same queue, track and place (to five seconds) as the last save.
        case unchanged
    }

    @discardableResult
    public func saveNow() -> SaveOutcome {
        guard mayUseServerSlot else { return .unavailable }
        // Device-only tracks (clippings, Add Music's "Keep on this device") are `file://` ids
        // carrying a local path: the server's queue never sees them.
        let all = controller.queue
        let songs = all.filter { !$0.isLocalOnly }
        guard !songs.isEmpty else { return .emptyQueue }
        let playing = controller.nowPlaying.flatMap { $0.isLocalOnly ? nil : $0 }
        let current = playing?.id
        let index = songs.count == all.count ? controller.currentIndex
            : (current.flatMap { id in songs.firstIndex { $0.id == id } } ?? 0)
        let position = playing == nil ? 0 : Int(controller.currentTime * 1000)
        let ids = songs.map(\.id)
        // Skip a save when nothing moved — backgrounding right after pausing is common. The
        // order is part of it: a reorder of the same songs used to count as unchanged and was
        // never saved (C2-20).
        let order = SHA256.hash(data: Data(ids.joined(separator: "\u{1F}").utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let signature = "\(current ?? "-"):\(index):\(position / 5000):\(order)"
        guard signature != lastSavedSignature else { return .unchanged }
        lastSavedSignature = signature
        Task { [weak self, server] in
            let saved = await server.saveQueue(ids, current, position, index)
            // A save that failed must not make the next identical one read as unchanged, or
            // the queue is never saved until something moves (C2-20).
            if !saved, let self, self.lastSavedSignature == signature { self.lastSavedSignature = nil }
        }
        return .sent
    }
}
