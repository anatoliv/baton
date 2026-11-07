import AVFoundation
import Foundation
import Observation
import OSLog
import BatonSubsonicKit
import BatonSubsonicModels

let streamingLog = Logger(subsystem: "io.tonebox.baton", category: "StreamingPlayback")

/// Streams music from a Navidrome (Subsonic) server and plays it locally. A deliberate
/// **sibling** to the recording-playback `PlaybackController`: it owns its own renderer and
/// never shares state, so music and recording review can't fight over the transport.
///
/// **It decides what to play; a `PlaybackDeck` renders it.** Everything here is policy — the
/// queue, repeat and shuffle, scrobbling, now-playing, persistence, the retry ladder, and
/// which deck takes a given track. The audio itself is `AVPlayerDeck`'s (podcasts,
/// downloads, local files, and every stream when the experiment is off) or
/// `EngineDeckBridge`'s (library streams, when it is on). Before Stage 5b the AVPlayer half
/// lived inline here and every transport verb was written twice, chosen between at
/// twenty-two hand-written branch sites.
///
/// The queue drives play/next/previous; volume is a per-player volume (0–100)
/// that never touches the CoreAudio system master (`OutputVolumeController`).
/// Tracks play as a **hard cut** by default, or **crossfade** into each other when
/// `crossfadeSeconds > 0` (a second player overlaps the transition). The queue is persisted
/// and restored **paused** across launches. Recording/dictation auto-pauses
/// playback via `suspendForCapture()` / `resumeAfterCapture()`.
@MainActor
@Observable
public final class StreamingPlaybackController: RemotePlayerContext {
    public enum State: Equatable {
        case idle
        case loading
        case playing
        case paused
        case error(String)
    }

    /// Optional host admission hook, before a deck starts or resumes. Used by the phone's
    /// session owner to stop a received song before library playback takes over.
    @ObservationIgnored public var onPlaybackStarting: (@MainActor () -> Void)?
    // Late deck callbacks/backoffs must not reclaim output after a receiver handoff.
    @ObservationIgnored private var outputRelinquished = false
    @ObservationIgnored private var playbackAdmissionObservers: [UUID: @MainActor () -> Void] = [:]
    /// Scoped observers coexist with the host hook and can release only their own token.
    public func observePlaybackAdmission(_ callback: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        playbackAdmissionObservers[token] = callback
        return token
    }
    public func releasePlaybackAdmission(_ token: UUID) { playbackAdmissionObservers.removeValue(forKey: token) }
    /// Shared by library decks and the bound raw-radio engine before rendering starts.
    public func admitPlayback() {
        outputRelinquished = false
        onPlaybackStarting?()
        let callbacks = Array(playbackAdmissionObservers.values)
        for callback in callbacks { callback() }
    }
    public private(set) var state: State = .idle

    /// A brief, user-facing confirmation for a music action (Add to Queue, Play Next,
    /// Download…), shown as a toast by the Music UI. A fresh `id` on every post makes the
    /// toast re-trigger even when the text repeats. Set via `postToast`.
    public struct Toast: Equatable, Identifiable {
        public let id = UUID()
        public let text: String
        public let symbol: String
        /// How long the UI holds it. Confirmations ("Added to queue") are glanceable, but a
        /// failure now carries a diagnosis ("HTTP 401 · missing bearer token") that can't be read
        /// in the default beat — so callers reporting an error ask for longer.
        public var seconds: Double = 1.9
    }

    public private(set) var toast: Toast?

    /// Post a transient confirmation toast (auto-dismissed by the UI). Call from the main
    /// actor; several actions across the browse rows funnel their feedback through here so
    /// there's always a visible response even when the queue popover isn't open.
    public func postToast(
        _ text: String,
        symbol: String = "checkmark.circle.fill",
        seconds: Double = 1.9
    ) {
        toast = Toast(text: text, symbol: symbol, seconds: seconds)
    }

    /// Ordered play queue. Persisted across launches.
    public private(set) var queue: [NavidromeSong] = [] {
        didSet { nowPlayingMayHaveChanged() }
    }
    /// Index of the current track within `queue` (valid only when non-empty).
    public private(set) var currentIndex: Int = 0 {
        didSet { nowPlayingMayHaveChanged() }
    }
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0

    /// True while an async `seek(to:)` is in flight — makes the periodic clock observer
    /// skip its update so it can't snap the scrubber back before the seek lands.
    @ObservationIgnored private var isSeeking = false
    /// Stamps each seek so only the newest one's completion clears `isSeeking`.
    @ObservationIgnored private var seekGeneration = 0

    /// Seconds of audio that have actually **played** for the current track.
    ///
    /// Not the playhead: seeking forward doesn't listen to what it skipped, and seeking back
    /// re-listens. Accumulated from the clock observer, counting only small forward steps, so a
    /// seek contributes nothing. This is the one number that says whether a track was really
    /// listened to — everything derivable from the server's log measures bytes delivered, and a
    /// long track buffers completely within minutes however briefly you stay.
    @ObservationIgnored private var listenedSeconds: TimeInterval = 0
    /// The clock reading at the previous observer tick, to difference against.
    @ObservationIgnored private var lastClockSample: TimeInterval?
    /// A gap larger than this between ticks is a seek or a stall, not listening. The observer
    /// fires every 0.25 s, so this is generous while still excluding any real jump.
    public static let maxListenStep: TimeInterval = 2.0

    /// The track `listenedSeconds` is being accumulated for, with its length — held separately
    /// because the report is emitted *after* `nowPlaying` has already moved on.
    @ObservationIgnored private var listeningTrack: (song: NavidromeSong, duration: TimeInterval)?

    /// Emitted when a track is left, with how much of it actually played. The honest answer to
    /// "did you listen to this", which nothing derived from the server's access log can give.
    public var onListenFinished: ((NavidromeSong, TimeInterval, TimeInterval) -> Void)?

    /// Close out the current track's listening record and start a fresh one for `song`.
    private func rotateListenRecord(to song: NavidromeSong?) {
        if let previous = listeningTrack, listenedSeconds >= 1 {
            onListenFinished?(previous.song, listenedSeconds, previous.duration)
            // The play-event log closes here too: by the time the next track starts, the
            // playhead and `nowPlaying` already belong to it, so that is too late to say what
            // was left and how much of it was heard. The start time is still the outgoing one.
            playbackEvents.record(song: previous.song, startedAt: currentTrackStartedAt,
                                  listenedSeconds: listenedSeconds, reason: pendingEventReason)
        }
        pendingEventReason = .interrupted
        listenedSeconds = 0
        lastClockSample = nil
        listeningTrack = song.map { ($0, Double($0.duration ?? 0)) }
    }

    /// How many times an early end-of-stream has been refused and re-requested for this track.
    /// Bounded, because the refusal is a *diagnosis* — a genuinely truncated or unreadable file
    /// also ends early, and retrying that forever would wedge the queue on it rather than moving
    /// on. Past the cap the end is taken at face value. Reset by any genuine new track.
    @ObservationIgnored private var spuriousEndRecoveries = 0
    public static let maxSpuriousEndRecoveries = 3

    /// True while the transport intends to play but audio isn't flowing yet — a
    /// buffering/stall signal derived from `AVPlayer.timeControlStatus`. Drives the
    /// spinner in the now-playing surfaces so a cold stream doesn't look frozen.
    public private(set) var isBuffering = false

    /// Muted independently of `volumePercent` (the slider still shows the level).
    /// Raising the volume unmutes.
    public private(set) var isMuted = false

    /// When set, playback pauses at this instant (sleep timer). Exposed so the UI can
    /// show a live countdown; the actual pause is driven by `sleepTimerTask`.
    public var sleepTimerEndsAt: Date?
    /// Sleep-timer variant that pauses when the current track finishes rather than at
    /// a fixed time. Checked in `handleEnded`.
    public var sleepAfterCurrentTrack = false
    public var sleepTimerTask: Task<Void, Never>?

    /// Repeat mode: off (stop at end), all (loop the queue), one (replay track).
    public private(set) var repeatMode: RepeatMode = .off
    /// Whether shuffle is on. Toggling saves/restores the pre-shuffle order.
    public private(set) var isShuffled = false
    private var orderBeforeShuffle: [NavidromeSong]? {
        didSet { if orderBeforeShuffle == nil { shuffleOrigin = nil } }
    }
    /// While shuffled, each queue slot's position in `orderBeforeShuffle`. Edits made while
    /// shuffled (Play Next, removal, reordering) are applied to the order shuffle returns to
    /// by position, not by looking the song up, because the same song can be queued twice
    /// Nil, or a count that no longer matches the queue, falls back to ids.
    private var shuffleOrigin: [Int]?
    private var shuffleOriginIsValid: Bool { orderBeforeShuffle != nil && shuffleOrigin?.count == queue.count }

    /// Songs appended to the end of the queue also join the end of the order shuffle returns
    /// to, or turning shuffle off would drop them. Call after appending them to `queue`.
    private func noteAppendedWhileShuffled(_ songs: [NavidromeSong]) {
        guard var original = orderBeforeShuffle else { return }
        let base = original.count
        original.append(contentsOf: songs)
        let origin = shuffleOrigin
        orderBeforeShuffle = original
        shuffleOrigin = origin.map { $0 + Array(base ..< base + songs.count) }
    }

    /// Continuous radio: when the queue is about to run dry, auto-append tracks similar to
    /// the current one so playback keeps going instead of stopping. Persisted. Has no
    /// effect unless `relatedProvider` is wired (AppModel does that).
    public var autoplayEnabled: Bool = false {
        didSet {
            guard autoplayEnabled != oldValue else { return }
            defaults.set(autoplayEnabled, forKey: Self.autoplayKey)
            if autoplayEnabled { extendQueueIfNeeded() } // top up immediately if near the end
        }
    }
    /// Injected "more like this" fetcher, wired to the library by AppModel. Nil ⇒ autoplay
    /// can't extend (the toggle still persists, it just does nothing until wired).
    @ObservationIgnored public var relatedProvider: (@MainActor (NavidromeSong) async -> [NavidromeSong])?
    /// What follows the end of the queue once it exists: the rest of a book whose
    /// chapters are still being made or brought down. Not autoplay's "more like this" but more
    /// of the same thing, so it applies whatever the autoplay switch says.
    @ObservationIgnored public var continuationSource: (any QueueContinuationSource)?
    /// The one request for what follows the last track, by that track's id.
    @ObservationIgnored private var continuationFetch: (seedID: String, task: Task<Void, Never>)?
    /// A continuation that already said nothing more comes, kept for the end of its track.
    @ObservationIgnored private var continuationEnd: (seedID: String, reason: String?)?
    /// The state generation when the end of the queue began waiting for its continuation.
    @ObservationIgnored private var continuationWait: Int?
    /// What the player says about the end of the queue for a player view to show under the
    /// title: "Waiting for chapter 3" while it waits, or why it stopped there. Cleared when the
    /// next track loads or another queue starts.
    public private(set) var continuationNote: String?
    /// Called when a track actually starts playing — wired to the play-history log.
    @ObservationIgnored public var onTrackStarted: (@MainActor (NavidromeSong) -> Void)?
    /// Called after playback pauses (user, remote command, or interruption) — wired to
    /// the cross-device handoff saver so a paused queue is immediately continuable elsewhere.
    @ObservationIgnored public var onPause: (@MainActor () -> Void)?
    /// Called after `stop()` and when the queue plays out, the transport's other ways of halting.
    /// Wired to the shared-ledger push, so a book stopped here is where the other device's Play
    /// lands, and a book played to its end arrives there finished.
    @ObservationIgnored public var onStop: (@MainActor () -> Void)?
    /// Injected resume-offset lookup (podcasts). When it returns a value for the starting
    /// track, playback seeks there once the item is ready. Nil ⇒ always start at 0.
    @ObservationIgnored public var resumeOffsetProvider: (@MainActor (NavidromeSong) -> TimeInterval?)?
    /// Called periodically (~every 5 s) and at track end with the current position/duration —
    /// wired to `PodcastProgressStore` so episodes are resumable and get marked played.
    @ObservationIgnored public var onProgressUpdate: (@MainActor (_ song: NavidromeSong, _ time: TimeInterval, _ duration: TimeInterval) -> Void)?
    /// Called once per track when it crosses the scrobble threshold (half its length, or 4 min),
    /// with the wall-clock time the track *started* — wired to `ScrobbleService`. The start time
    /// (not "now") is the canonical scrobble timestamp Last.fm/ListenBrainz expect.
    @ObservationIgnored public var onScrobbleEligible: (@MainActor (NavidromeSong, Date) -> Void)?
    @ObservationIgnored private var scrobbledCurrent = false
    /// Wall-clock time the current track began — captured at every start path so a threshold
    /// scrobble (or a later offline retry) reports when playback actually started.
    @ObservationIgnored private var currentTrackStartedAt = Date()
    /// Why the current track is about to end. Set by whoever ends it; read once, when the
    /// next one starts.
    @ObservationIgnored private var pendingEventReason: PlaybackEventLog.Event.Reason = .interrupted
    /// What was played and for how long, for the music friend. Session-scoped. Recorded as
    /// each track's listening record closes (`rotateListenRecord`).
    public let playbackEvents = PlaybackEventLog()
    /// Attaches/detaches the equalizer audio-mix on a freshly-loaded item (AppModel wires
    /// this to the EQ). Nil ⇒ no EQ.
    @ObservationIgnored public var configureAudioMix: (@MainActor (AVPlayerItem) -> Void)?

    /// Re-apply the EQ mix to the current item (call when the EQ is toggled on/off).
    public func refreshAudioMix() {
        // Engine deck: the EQ is a node in the graph, toggled live with no reload —
        // MusicModel pushes band/enable changes straight to the deck.
        if engineOwnsPlayback { return }
        guard nowPlaying != nil, avDeck.hasCurrentItem else { return }
        // AVFoundation binds an item's audioMix (the EQ tap) when the item starts playing, NOT when
        // it's reassigned on a live item — so toggling the EQ on/off had no audible effect on the
        // current track. Reload the current track at its position so the tap attaches (EQ on) or
        // drops (EQ off) immediately. A no-op reassign suffices only when nothing is loaded.
        // (EQ live-toggle fix)
        let wasPlaying = state == .playing
        // Fetch from the current position rather than loading at 0 and seeking back: on a
        // transcode the server is still encoding, a seek to the playhead is exactly the seek that
        // can't land (see `StreamSeek`), so an EQ toggle mid-set would restart the track.
        // A continuation, not a new play — the listener never left the track.
        loadCurrent(autoplay: wasPlaying, startingAt: currentTime, isContinuation: true)
    }
    /// Guards against overlapping autoplay fetches.
    @ObservationIgnored private var autoplayFetching = false

    /// A 0…1 fade envelope multiplied into the output volume — used for the sleep-timer
    /// fade-out (and available for other gentle fades). 1 = no fade.
    @ObservationIgnored public var fadeMultiplier: Float = 1

    /// The audio-focus duck's own envelope, so ducking under speech is a ramp rather than a step.
    ///
    /// **Why this is separate from `volumePercent`, which the duck also moves.** The duck
    /// deliberately writes the ducked level into the *persisted* volume: that is what makes it
    /// observable, and what lets `recoverStuckDuckFromPreviousSession()` put the level back if
    /// the app dies mid-duck. Ramping that value instead would mean twenty `UserDefaults`
    /// writes per fade and a persisted level that is briefly meaningless.
    ///
    /// So the persisted value still steps, and this envelope is set to exactly cancel the step
    /// at the instant it happens, then ramped to 1. Effective level is `percent × envelope`, so
    /// the two moves are level-continuous where they meet and the listener hears one smooth
    /// slope. Not persisted, and reset to 1 on any release, so a crash can never strand it.
    ///
    /// **Why not reuse `fadeMultiplier`:** that is the sleep timer's, and a summary arriving
    /// during a sleep fade would otherwise fight it — the last writer would win and the timer's
    /// fade-to-silence would jump back up. Two independent envelopes multiply, which is the
    /// correct composition for two independent reasons to be quieter.
    @ObservationIgnored public var duckEnvelope: Float = 1
    @ObservationIgnored var duckRampTask: Task<Void, Never>?
    /// A gentle alarm's rise: a third independent envelope, multiplied in like
    /// the other two, so it is never above the person's volume and never fights the sleep fade
    /// or the duck. 1 when no alarm is rising. Set only by `AlarmVolumeRamp` through
    /// `startWakeRamp`; the person changing the volume ends it (`cancelWakeRamp`).
    @ObservationIgnored public internal(set) var wakeEnvelope: Float = 1
    @ObservationIgnored var wakeRamp: AlarmVolumeRamp?
    @ObservationIgnored var wakeRampTask: Task<Void, Never>?
    @ObservationIgnored private var fadeTask: Task<Void, Never>?

    /// Track-to-track loudness normalization using the server's ReplayGain/R128 data —
    /// applied as a per-track volume multiplier (no DSP, no latency). Persisted.
    public var loudnessMode: LoudnessMode = .off {
        didSet {
            guard loudnessMode != oldValue else { return }
            defaults.set(loudnessMode.rawValue, forKey: Self.loudnessKey)
            applyVolume()
        }
    }
    /// Extra pre-amp on top of the ReplayGain adjustment, in dB. Persisted.
    public var loudnessPreampDB: Double = 0 {
        didSet {
            guard loudnessPreampDB != oldValue else { return }
            defaults.set(loudnessPreampDB, forKey: Self.loudnessPreampKey)
            applyVolume()
        }
    }
    /// Crossfade duration between tracks, in seconds. 0 = a classic hard cut (unchanged
    /// behavior); >0 overlaps the outgoing and incoming track. Persisted.
    public var crossfadeSeconds: Double = 0 {
        didSet {
            guard crossfadeSeconds != oldValue else { return }
            defaults.set(crossfadeSeconds, forKey: Self.crossfadeKey)
            // Turning crossfade on disables gapless (they're mutually exclusive); drop any
            // preloaded gapless item so the crossfade path owns the transition.
            preloadGaplessNextIfNeeded()
        }
    }
    /// True (sample-accurate) gapless playback: with no crossfade, preload the next track
    /// into the `AVQueuePlayer` so the OS advances to it with *no* gap at all — albums
    /// recorded without gaps (live, DJ, classical) flow seamlessly, with none of the
    /// stream-buffering pause a reload would cause. Persisted. Ignored when crossfade > 0
    /// (that already overlaps tracks).
    ///
    /// Defaults to on (owner decision, 2026-09-09): the listing and onboarding already lead
    /// with gapless, and it never ran for anyone who hadn't opened Settings. An install that
    /// never touched the key gets the new default; a stored value — including an explicit
    /// `false` from someone who turned it off — is still respected. See the
    /// `object(forKey:) == nil` check in `init` below.
    public var gaplessEnabled: Bool = false {
        didSet {
            guard gaplessEnabled != oldValue else { return }
            defaults.set(gaplessEnabled, forKey: Self.gaplessKey)
            // Preload (or, when turned off, discard) the next item to match the new mode.
            preloadGaplessNextIfNeeded()
        }
    }
    /// When on, the gapless next-track prefetch is skipped on metered connections
    /// (cellular / personal hotspot / Low Data Mode) — playback still works, the streamed
    /// handoff just isn't pre-cached. Persisted.
    ///
    /// Stays off by default even though `gaplessEnabled` flipped to on (2026-09-09): the
    /// prefetch reuses `annotatedStreamURL` → `streamURLProvider`, which already caps a
    /// metered connection's bitrate via `NetworkReachability.streamQuality` (`.high`,
    /// 320 kbps, unless the user raised it) — the same cap normal mid-track streaming gets.
    /// A prefetch is not *extra* cellular data over a session: the next track streams either
    /// way, gapless just fetches it a few seconds earlier. The only incremental cost is one
    /// track's worth of wasted bytes if playback stops or skips right at the boundary, which
    /// `gaplessPrefetcher.reap` already bounds. No evidence of a real cellular-bill regression
    /// from flipping `gaplessEnabled`, so this default is left alone.
    public var gaplessPrefetchWifiOnly: Bool = false {
        didSet {
            guard gaplessPrefetchWifiOnly != oldValue else { return }
            defaults.set(gaplessPrefetchWifiOnly, forKey: Self.gaplessWifiOnlyKey)
        }
    }

    /// How far the music dims (target volume %) when something needs to be heard over it — a
    /// spoken summary, or an agent taking cooperative audio focus in `duck` mode (dictation /
    /// recording). This is the level for spoken summaries and the **default** for an agent duck;
    /// an `audio_focus` call may still pass its own `duckToPercent` to override it per request.
    /// Restored on release. Persisted.
    public var duckPercent: Int = 20 {
        didSet {
            let clamped = max(0, min(duckPercent, 100))
            if clamped != duckPercent { duckPercent = clamped; return }
            guard duckPercent != oldValue else { return }
            defaults.set(duckPercent, forKey: Self.duckKey)
        }
    }

    public enum RepeatMode: String, CaseIterable { case off, all, one }

    public enum LoudnessMode: String, CaseIterable, Identifiable {
        case off, track, album
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .off: "Off"
            case .track: "Track"
            case .album: "Album"
            }
        }
    }

    /// Where the current queue was started from (a playlist, album, radio, …) so the
    /// UI can show "Playing from <playlist>" and highlight the source. Persisted with
    /// the queue.
    public struct QueueSource: Equatable, Codable, Sendable {
        public var label: String
        public var kind: Kind
        /// Source entity id when applicable (e.g. a playlist id) — lets the grid
        /// highlight the playing playlist.
        public var id: String?

        public init(label: String, kind: Kind, id: String? = nil) {
            self.label = label
            self.kind = kind
            self.id = id
        }

        public enum Kind: String, Codable, Sendable { case playlist, album, artist, radio, search, liked, song, folder }

        public var icon: String {
            switch kind {
            case .playlist: "music.note.list"
            case .album: "square.stack"
            case .artist: "music.mic"
            case .radio: "dot.radiowaves.left.and.right"
            case .search: "magnifyingglass"
            case .liked: "heart.fill"
            case .song: "music.note"
            case .folder: "folder"
            }
        }
    }

    /// The current queue's origin, if known. Set by `play(_:source:)`.
    public private(set) var queueSource: QueueSource?

    /// The ids `queueSource` itself put in the queue, so a collection's Play button can tell
    /// "this album is playing" from "the queue has run on past this album" (continuation,
    /// Play Next, Add to Queue keep the source but are not the album). Nil when unknown: a
    /// queue restored from a build that did not record it. See `CollectionPlayState`.
    public private(set) var queueSourceSongIDs: Set<String>?

    // Queue-advance decision logic (the pure `Advance` enum + `onTrackEnd`/`onManualNext`) lives
    // in StreamingPlaybackController+Advance.swift — first extraction of the decomposition.

    /// Player volume as a percentage 0–100. Mapped to `AVPlayer.volume` (0…1).
    /// Persisted; does NOT move the macOS system output volume.
    /// The speed the decks are playing at right now: `spokenRate` while a podcast episode or a
    /// book chapter plays, 1× for everything else. Read-only: set `spokenRate`.
    /// Applied through `AVPlayer.defaultRate` so pause/resume and gapless item advances keep the
    /// chosen speed instead of snapping back to 1×.
    public internal(set) var playbackRate: Float = 1.0 {
        didSet {
            let clamped = min(2.0, max(0.5, playbackRate))
            if playbackRate != clamped { playbackRate = clamped; return }
            eachDeck { $0.setPlaybackRate(clamped) }
            if oldValue != playbackRate { pushNowPlaying() }
        }
    }

    /// The speed for spoken items: podcasts and books alike, 0.75×–2×, pitch preserved.
    /// Remembered across launches and synced between devices (`spokenRateKey`). See
    /// `StreamingPlaybackController+SpokenRate.swift`.
    public var spokenRate: Float = 1.0 {
        didSet {
            let clamped = SpokenPlaybackOptions.clampRate(spokenRate)
            if spokenRate != clamped { spokenRate = clamped; return }
            // Only a real change is written: rewriting an adopted value would stamp it as a
            // local edit for `PreferenceSync`, the class of bug.
            if !adoptingStoredSpokenRate,
               (defaults.object(forKey: Self.spokenRateKey) as? Double).map(Float.init) != clamped {
                defaults.set(Double(clamped), forKey: Self.spokenRateKey)
            }
            let target = effectiveRateForNowPlaying
            if playbackRate != target { playbackRate = target }
        }
    }

    /// Whether an item is speech and so plays at `spokenRate`. Podcast episodes by default; the
    /// apps add book chapters and other clippings, which only they can recognise.
    @ObservationIgnored public var isSpokenItem: @MainActor (NavidromeSong) -> Bool = { $0.isPodcastEpisode } {
        didSet { rateResolvedForID = nil; nowPlayingMayHaveChanged() }
    }
    @ObservationIgnored var rateResolvedForID: String?
    @ObservationIgnored var adoptingStoredSpokenRate = false

    public var volumePercent: Int = 70 {
        didSet {
            let clamped = max(0, min(volumePercent, 100))
            if clamped != volumePercent { volumePercent = clamped; return }
            applyVolume()
            defaults.set(clamped, forKey: Self.volumeKey)
        }
    }

    /// The track playing (or paused/loaded) right now, if any.
    public var nowPlaying: NavidromeSong? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    public var isPlaying: Bool {
        state == .playing
    }

    // MARK: - Internals

    /// The AVPlayer renderer. Always present — it is what plays podcasts, downloads, local
    /// files and internet radio, and what the engine degrades back to.
    ///
    /// It used to be an `AVQueuePlayer` inline in this file, which is why every transport
    /// verb here was written twice: once through the deck the engine gave us, once through
    /// the player it did not. (Stage 5b)
    @ObservationIgnored private let avDeck = AVPlayerDeck()
    /// The AVPlayer deck's output volume, for a test of what is heard.
    var avDeckVolumeForTesting: Float { avDeck.player.volume }

    /// The deck rendering the current track. One question, asked one way — the routing
    /// decision now happens at load and nowhere else.
    private var activeDeck: any PlaybackDeck {
        engineOwnsPlayback ? (engineDeck ?? avDeck) : avDeck
    }

    /// Push a setting to every deck, not only the one currently rendering.
    ///
    /// Level, rate, loudness and the stall timeout are idempotent state, and a deck that
    /// receives them only while it happens to own playback carries a stale value into the
    /// moment it takes over. That is the shape of the mute bug documented at `toggleMute`:
    /// `applyVolume()` was the only path that reached the engine deck, so muting did nothing
    /// audible on an engine-owned track until some unrelated volume event happened to run.
    private func eachDeck(_ body: (any PlaybackDeck) -> Void) {
        body(avDeck)
        if let engineDeck { body(engineDeck) }
    }

    // MARK: - Experimental engine deck (feat/audio-engine)

    /// The pluggable AVAudioEngine deck (docs/audio-engine-rearchitecture.md §6, stage 1).
    /// When attached, **library stream tracks** play through it — EQ and live metering on
    /// streams, in-spool + `timeOffset` seeks — while podcasts, local files, and radio
    /// stay on AVPlayer. All queue/focus/scrobble policy in this type is unchanged; the
    /// deck is only ever the thing that renders audio. Nil in production by default.
    ///
    /// Held as the seam rather than as a concrete type: the routing branches this type is
    /// full of exist because there are two renderers, and a second implementation cannot be
    /// held at all while this field names one of them. (Stage 5b)
    @ObservationIgnored private var engineDeck: (any PlaybackDeck)?
    /// True while the *current* track is playing on the engine deck — the routing flag
    /// every transport verb consults. False the moment a non-routable track loads.
    ///
    /// Observable, and public, because the UI has to ask the same question the transport
    /// does. The now-playing bar used to swap in the per-app output picker whenever a deck
    /// was *attached*, which is not the same thing: playing a podcast with a device chosen
    /// left the picker claiming a route it did not control while AVPlayer rendered to the
    /// system default. It changes about once per track load, so observing it is cheap.
    public private(set) var engineOwnsPlayback = false {
        didSet {
            guard engineOwnsPlayback != oldValue else { return }
            // Metering follows ownership, and it does so here rather than at the five
            // places that assign this flag — the lesson of every engine bug found by ear
            // so far is that a rule spread across call sites is a rule that will be missed
            // at one of them.
            //
            // The render tap was installed once by each host and never removed
            // (`stopMetering` had a single caller, `shutdown()`, which production never
            // runs), so it analysed whatever the graph rendered — silence included — forty
            // times a second for the life of the process, whether or not the engine was
            // playing anything.
            if engineOwnsPlayback {
                engineDeck?.resumeMetering()
            } else {
                engineDeck?.suspendMetering()
            }
        }
    }
    #if DEBUG
    public var engineOwnsPlaybackForTesting: Bool { engineOwnsPlayback }
    /// Whether a manual skip would blend or hard-cut. The routing decision is the whole of
    /// §3.3, and asserting it on the source text (as `EngineDeckSkipTests` must, for the
    /// shape of the guard) cannot tell whether a *podcast* still blends with a deck attached.
    @discardableResult
    public func beginSkipBlendForTesting(to index: Int) -> Bool { beginSkipBlend(to: index) }
    #endif

    /// Builds the deck the first time a track genuinely wants it, for hosts that cannot
    /// build one at launch.
    ///
    /// The Mac attaches its deck in the composition root and never needs this. The phone
    /// does: an `AVAudioEngine` cannot start until the `AVAudioSession` is active, and
    /// activating the session at launch interrupts whatever the user is already listening
    /// to — Spotify, a podcast — before they have asked Baton for anything. Those two
    /// rules are in direct conflict, and a provider is what resolves them: the phone hands
    /// over a closure, and it runs at the first moment a routable track is about to play,
    /// which is precisely when activating the session is warranted.
    ///
    /// Called at most once. A provider that returns nil (no output, engine refused to
    /// start) is not retried — the host silently keeps AVPlayer, which is the correct
    /// degradation and matches what the Mac does with a failed `deviceBridge()`.
    @ObservationIgnored public var engineDeckProvider: (@MainActor () -> (any PlaybackDeck)?)?
    @ObservationIgnored private var engineDeckResolved = false

    /// The deck, building it on first demand. Call *after* establishing that the track is
    /// engine-routable, never before: resolving eagerly would spin up an audio engine to
    /// play a podcast, and on the phone would activate the audio session to do it.
    private func resolveEngineDeck() -> (any PlaybackDeck)? {
        if let engineDeck { return engineDeck }
        guard !engineDeckResolved, let provider = engineDeckProvider else { return nil }
        engineDeckResolved = true
        guard let deck = provider() else { return nil }
        attachEngineDeck(deck)
        return engineDeck
    }

    #if DEBUG
    /// The lazy-resolution rules (once only, nil is final, detach re-arms) decide whether
    /// the phone plays with an equalizer or silently without one, and they are not
    /// observable from outside without driving real audio. Exposed for tests only.
    @discardableResult
    public func resolveEngineDeckForTesting() -> (any PlaybackDeck)? { resolveEngineDeck() }
    #endif

    /// Move the track that is already playing onto whichever deck now applies.
    ///
    /// Without this, attaching or detaching the deck only affects the *next* track, so a
    /// host that flips its experimental setting mid-listen appears to do nothing at all —
    /// which is exactly how the iPhone shipped: the toggle promised it would take effect on
    /// the next track and in fact took effect on the next *launch*, so switching equalizer
    /// presets stayed silent and looked like a broken equalizer rather than an inert switch.
    ///
    /// Reloads at the playhead as a continuation, the same way `refreshAudioMix` does for
    /// the EQ tap — fetching from the current position rather than restarting, because on a
    /// cold transcode a seek back to the playhead is precisely the seek that cannot land.
    public func reloadCurrentTrackForDeckChange() {
        guard nowPlaying != nil else { return }
        loadCurrent(autoplay: state == .playing, startingAt: currentTime, isContinuation: true)
    }

    /// Attach (or detach, with nil) the experimental engine deck. Wired here, in the main
    /// file, because the deck's callbacks need this type's private clock/scrobble state —
    /// they ARE the periodic-observer body for engine-owned tracks.
    public func attachEngineDeck(_ deck: (any PlaybackDeck)?) {
        if deck == nil, engineOwnsPlayback { engineDeck?.stop(); engineOwnsPlayback = false }
        // Detaching re-arms the provider. iOS media-services reset leaves every audio
        // object dead, and recovery is exactly "throw this deck away and let the next
        // track build a new one" — which a one-shot latch would refuse to do, leaving the
        // phone silently on AVPlayer until relaunch.
        if deck == nil { engineDeckResolved = false }
        engineDeck = deck
        // The user's stall timeout is a setting; it was inert whenever the engine owned
        // playback, because nothing carried it across the bridge.
        deck?.setStallTimeout(stallTimeoutSeconds)
        guard let deck else { return }
        wire(deck, isEngine: true)
    }

    /// Wire a deck's three signals to this type's policy.
    ///
    /// Both decks land on the *same* handlers, and each callback is gated on whether the
    /// deck it came from is the one that owns playback right now. That gate is what used to
    /// be written by hand at the top of two separate observer bodies — `guard
    /// engineOwnsPlayback` in one, `guard !engineOwnsPlayback` in the other — and getting it
    /// wrong is how the playhead ended up with two publishers, jumping and snapping back on
    /// every Next. There is one clock body now, so there is nothing left to keep in step.
    private func wire(_ deck: any PlaybackDeck, isEngine: Bool) {
        deck.onClock = { [weak self] time, deckDuration, buffering in
            guard let self, engineOwnsPlayback == isEngine else { return }
            handleClock(time: time, duration: deckDuration, buffering: buffering)
        }
        deck.onEnded = { [weak self] in
            guard let self, !outputRelinquished, engineOwnsPlayback == isEngine else { return }
            // The engine already refused any spurious early EOF itself (its own bounded
            // re-request ladder), so an end reported from there is genuine by construction —
            // hence the playhead is moved to the end before `handleEnded`'s own spurious-end
            // check, which would otherwise re-request a track that really finished.
            if isEngine { currentTime = duration }
            handleEnded()
        }
        deck.onFailure = { [weak self] message in
            guard let self, !outputRelinquished, engineOwnsPlayback == isEngine else { return }
            // `afterEngineLadder`, because the engine only ever reports `.error` once it has
            // already retried this track at the playhead three times with backoff. Running
            // the host's identical ladder on top of that multiplied them: one dead track
            // cost about sixteen fetch cycles and half a minute of dead air.
            handleLoadFailure(message, afterEngineLadder: isEngine)
        }
    }

    /// The AVPlayer deck's extra signals — the ones with no engine counterpart, because the
    /// engine answers those questions inside itself.
    private func wireAVDeck() {
        wire(avDeck, isEngine: false)
        avDeck.hostIntendsToPlay = { [weak self] in self?.state == .playing }
        avDeck.configureItem = { [weak self] item in self?.configureAudioMix?(item) }
        avDeck.onBuffering = { [weak self] buffering in
            guard let self, !engineOwnsPlayback else { return }
            isBuffering = buffering && state == .playing
        }
        avDeck.onItemReady = { [weak self] in
            guard let self, !engineOwnsPlayback else { return }
            consecutiveFailures = 0
            isBuffering = false
            if let target = pendingSeek {
                pendingSeek = nil
                seek(to: target, freshIntent: false)
            }
        }
        avDeck.onSeekLanded = { [weak self] in
            guard let self, !engineOwnsPlayback else { return }
            isSeeking = false
        }
        avDeck.onDuration = { [weak self] seconds in
            guard let self, !engineOwnsPlayback, seconds != duration else { return }
            duration = seconds
            pushNowPlaying()
        }
        avDeck.onReloadStream = { [weak self] offset in
            guard let self, !engineOwnsPlayback else { return }
            reloadStream(startingAt: offset)
        }
    }

    /// Whether a clock tick should save listening progress: about every 5 s of the playhead,
    /// and never once stopped. Stop rewinds the AVPlayer to 0:00 after its fade, and that
    /// rewind's tick used to be saved as the listener's place, so stopping a book in chapter 2
    /// at 0:30 left it at 0:00 of chapter 2 on both devices. A pause, or a seek
    /// while paused, still saves.
    nonisolated static func progressSaveDue(state: State, time: TimeInterval, lastSaved: TimeInterval,
                                            duration: TimeInterval) -> Bool {
        state != .idle && duration > 1 && abs(time - lastSaved) >= 5
    }

    /// Save the place where listening halts, at once, on Pause and on Stop.
    ///
    /// The clock saves only every 5 s of the playhead, and a paused or stopped clock never moves
    /// again, so the place the book's ledger held, and that the push sent to the other
    /// device, was the last 5 s mark: up to 5 s short, and after a chapter had just ended into
    /// the next one, the end of the chapter before, which the other device played again from
    /// the top. Not while a resume offset is still to be applied (the playhead is not there
    /// yet), not once stopped, and not mid-blend (the clock is the outgoing item's).
    private func saveProgressWhereHalted() {
        guard let song = nowPlaying, state != .idle, pendingResumeOffset == nil, duration > 1 else { return }
        lastProgressSaveTime = currentTime
        onProgressUpdate?(song, currentTime, duration)
    }

    /// One clock body, for whichever deck is rendering.
    ///
    /// This was two: an `AVPlayer` periodic observer and the engine bridge's 4 Hz tick, each
    /// carrying its own copy of the listening accumulator, the progress save, the queue
    /// persist and the scrobble threshold. The deck-specific halves — the stream offset, the
    /// stall recovery nudge, the parked-player end fallback — went with the deck that owns
    /// them, and what is left is the same for both.
    private func handleClock(time: TimeInterval, duration deckDuration: TimeInterval, buffering: Bool) {
        // Only one thing may publish the playhead at a time, and during a blend the deck is
        // still rendering the *outgoing* track while every observable property has already
        // moved to the incoming one. Publishing here would put the bar back on the old
        // track's position and snap it forward again when the ramp promotes.
        guard !isCrossfading else { return }
        // A replacement/reload opens a local item at zero before its ready callback can seek.
        // That interim clock is not a new listening position.
        guard pendingSeek == nil else { return }
        // A host-side seek holds the scrubber at the target until the deck's clock reaches
        // it, so a tick already in flight can't snap it back to where it was.
        if isSeeking {
            guard abs(time - currentTime) < 1.0 else { return }
            isSeeking = false
        }
        currentTime = time
        if deckDuration > 1, abs(deckDuration - duration) > 1 { duration = deckDuration }
        isBuffering = buffering && state == .playing
        // Accumulate real listening: only small forward steps, so a seek (or a stall's
        // catch-up) adds nothing. See `listenedSeconds`.
        if let previous = lastClockSample {
            let step = time - previous
            if step > 0, step <= Self.maxListenStep {
                listenedSeconds += step
                // Audio is playing, which ends a failure run. The AVPlayer deck also clears it
                // when an item is ready; the engine deck has no such signal, only this one.
                if state == .playing { consecutiveFailures = 0 }
            }
        }
        lastClockSample = time
        // Resume: once the item is ready (duration known), jump to the saved offset exactly
        // once. Done here rather than at track start because the item may not be seekable
        // and its duration may be unknown until audio actually flows.
        if let offset = pendingResumeOffset, duration > 1 {
            pendingResumeOffset = nil
            if PlaybackResume.shouldResume(offset: offset, duration: duration) {
                lastProgressSaveTime = offset
                seek(to: offset)
                return
            }
        }
        // Persist listening progress (podcasts, book chapters) roughly every 5 s of playback.
        if let song = nowPlaying,
           Self.progressSaveDue(state: state, time: currentTime, lastSaved: lastProgressSaveTime, duration: duration) {
            lastProgressSaveTime = currentTime
            onProgressUpdate?(song, currentTime, duration)
        }
        // Persist queue + playhead ~every 15 s so a quit mid-track restores near the real
        // position (persistQueue otherwise only runs on transport events).
        if duration > 1, abs(currentTime - lastQueuePersistTime) >= 15 {
            lastQueuePersistTime = currentTime
            persistQueue()
        }
        // Fire an external scrobble once the track's been played long enough.
        if !scrobbledCurrent, let song = nowPlaying, duration > 30,
           currentTime >= MusicScrobbler.scrobbleThreshold(duration: duration) {
            scrobbledCurrent = true
            pendingEventReason = .finished
            onScrobbleEligible?(song, currentTrackStartedAt)
        }
        // Start a crossfade into the next track when we're within the crossfade window of
        // the end (opt-in; 0 keeps the classic hard cut).
        maybeStartCrossfade()
    }

    /// True while a track boundary is being blended. A belief about the audio, deliberately
    /// separate from `avDeck.isCrossfadeRampActive`, which is the truth: the two disagreeing
    /// is what once left a second player running that no transport action could stop.
    private var isCrossfading = false
    /// The queue index a running skip blend has already made current, or nil when no skip blend
    /// is running. `beginSkipBlend` moves the transport before the audio, so until promotion the
    /// outgoing track is still sounding under the incoming track's name.
    private var skipBlendTarget: Int?
    /// The track an end-of-track crossfade is blending into, by id, while one runs. The index
    /// the blend was aimed at stops naming it as soon as the queue changes under the blend (a
    /// Play Next inserts in front of it), so the landing and Play Next both find it by id
    ///
    private var crossfadeTargetID: String?
    /// The queue index of `crossfadeTargetID`, while an end-of-track crossfade runs.
    private var crossfadeTargetIndex: Int? {
        guard isCrossfading, skipBlendTarget == nil, let id = crossfadeTargetID else { return nil }
        let after = queue.indices.filter { $0 > currentIndex && queue[$0].id == id }
        return after.first ?? queue.firstIndex { $0.id == id }
    }

    // Test seams for the crossfade leak. The bug lived precisely in these two disagreeing,
    // so a test has to be able to put them out of step deliberately — that state is
    // otherwise only reachable through a timing race nobody can stage on demand.
    var crossfadeRampForTesting: CrossfadeRamp { avDeck.crossfadeRamp }
    var isCrossfadingForTesting: Bool { isCrossfading }
    func setCrossfadingForTesting(_ value: Bool) { isCrossfading = value }

    /// True when true-gapless is active: gapless toggle on and no crossfade set (a nonzero
    /// crossfade takes over the transition instead).
    private var isGaplessMode: Bool { gaplessEnabled && crossfadeSeconds < 0.05 }
    /// A position to seek to once the current item reaches `readyToPlay` — used to
    /// restore a persisted playhead without racing a fixed delay.
    private var pendingSeek: TimeInterval?
    /// Consecutive stream-load failures; guards the auto-skip so an all-unplayable
    /// queue can't loop forever.
    private var consecutiveFailures = 0
    /// Retries of the CURRENT track before giving up and skipping — a brief network blip
    /// shouldn't skip the track (let alone cascade through the queue). Reset on a genuine
    /// track change / successful load.
    private var sameTrackRetries = 0
    public static let maxSameTrackRetries = 3
    /// How long a deck may sit buffering before it treats the wait as a stall and recovers.
    /// User-configurable in Settings → Playback and clamped to a sane range: generous by
    /// default so a legitimately slow connection still fills its buffer, but low enough that
    /// a blocked one recovers promptly. A retry preserves the playhead, so even a premature
    /// fire just resumes in place. Persisted.
    public var stallTimeoutSeconds: Double = 20 {
        didSet {
            let clamped = min(max(stallTimeoutSeconds, Self.minStallTimeout), Self.maxStallTimeout)
            if clamped != stallTimeoutSeconds { stallTimeoutSeconds = clamped; return }
            guard stallTimeoutSeconds != oldValue else { return }
            eachDeck { $0.setStallTimeout(stallTimeoutSeconds) }
            defaults.set(stallTimeoutSeconds, forKey: Self.stallTimeoutKey)
        }
    }
    public static let defaultStallTimeout: Double = 20
    public static let minStallTimeout: Double = 5
    public static let maxStallTimeout: Double = 120
    /// True once the current track's end has been handled — de-dupes the end notification
    /// and the periodic-observer fallback. Reset on load / seek-off-end.
    private var didHandleEnd = false

    #if DEBUG
    /// Test instrumentation: counts how a track boundary was crossed so an integration
    /// test can prove it was truly gapless. A gapless boundary increments
    /// `gaplessAdvanceCountForTesting` (state reconciled onto the already-playing preloaded
    /// item — no reload); a hard reload increments `loadCurrentCountForTesting`.
    public private(set) var gaplessAdvanceCountForTesting = 0

    /// The URL the player is actually sounding right now.
    ///
    /// The one observation that separates "named the right track" from "played the right
    /// track". Every other signal — `nowPlaying`, `currentIndex`, the advance and reload
    /// counts — is our own bookkeeping, and the whole class of gapless bug is bookkeeping
    /// that disagrees with the audio. Only the item's own asset can settle it.
    public var currentItemURLForTesting: URL? { avDeck.currentItemURL }
    public var currentItemTimePitchForTesting: AVAudioTimePitchAlgorithm? { avDeck.currentItemTimePitchAlgorithm }
    public private(set) var loadCurrentCountForTesting = 0
    /// Counts how many times the queued gapless-next stream item was swapped for a local
    /// prefetched file (the zero-gap-on-streams path).
    public private(set) var gaplessLocalSwapCountForTesting = 0
    /// Exposes the private true-gapless-active predicate so a test can assert the
    /// gapless ⊕ crossfade mutual-exclusivity invariant (F3 — the audiophile crown
    /// jewels must never silently regress).
    public var isGaplessModeForTesting: Bool { isGaplessMode }
    /// `(rate, defaultRate)` of the player being heard.
    var deckPlayerRatesForTesting: (rate: Float, defaultRate: Float) { avDeck.playerRatesForTesting }
    /// Start the automatic crossfade into `index` now, without waiting for the window.
    func startCrossfadeForTesting(to index: Int, seconds: Double = 0.3) { startCrossfade(to: index, duration: seconds) }
    /// The queue index the deck's gapless look-ahead item stands for, or nil when none is queued.
    public var gaplessPreloadIndexForTesting: Int? { avDeck.preload?.index }
    /// The lengths of the current and gapless-next items as their assets report them.
    public var itemDurationsForTesting: (current: Double?, next: Double?) { avDeck.itemDurationsForTesting }
    #endif

    /// Owns the gapless prefetch machinery (in-flight tasks + the ephemeral disk cache + the
    /// downloader). The preloaded item itself lives in the main player's queue, so the swap +
    /// boundary reconciliation stay here; this owns only the self-contained prefetch subsystem.
    @ObservationIgnored private let gaplessPrefetcher: GaplessPrefetcher
    /// Whether the current network connection is metered (cellular / hotspot / Low Data).
    /// Injectable for tests; the default reads the shared `NetworkReachability`.
    @ObservationIgnored private let networkIsMetered: @MainActor () -> Bool
    /// Bridges to macOS Now Playing (Control Center, media keys). Off under XCTest.
    private let nowPlayingCenter = MusicNowPlayingCenter()
    private let systemNowPlaying: Bool
    /// Resolves a song's cover-art URL for the Now Playing artwork. Injectable; nil
    /// under test (system Now Playing is disabled there anyway).
    private let coverArtURLProvider: @MainActor (String) -> URL?

    // MARK: - Audio focus (owner-token capture coordination)

    /// A monotonically increasing stamp bumped on every **user- or external-initiated**
    /// transport change (play/resume/pause/next/previous/seek/stop). It is the
    /// "did the user intervene?" signal for audio focus: an owner captures its value at
    /// suspend time, and auto-resume is cancelled if the counter has moved since. The
    /// internal gapless-advance / end-of-track paths deliberately do NOT bump it — an
    /// auto-advance between suspend and release must not look like user intervention.
    @ObservationIgnored public var stateGeneration = 0

    /// Bump the intervention counter. Call from genuine user/external transport actions.
    private func bumpStateGeneration() { stateGeneration &+= 1 }
    /// Counts the listener's own volume changes, which are what end a duck (see
    /// `AudioFocusToken.volumeGeneration`). Module-internal for the audio-focus extension.
    @ObservationIgnored var volumeGeneration = 0

    /// Monotonic seek counter, exposed so observers (e.g. the MCP now-playing
    /// notification) can detect a seek on the *current* track — which changes neither
    /// state, track id, nor queue index and would otherwise be invisible.
    public var seekMarker: Int { seekGeneration }

    /// A one-shot claim on "pause the player for me, resume it when I'm done — but only if
    /// nothing else touched the transport in between". Handed out by
    /// `acquireAudioFocusSuspend(owner:)` and redeemed by `releaseAudioFocus(_:)`.
    /// Prepares the player for cross-process control (a separate app can duck for owner X
    /// and resume only if X ducked and the user didn't intervene).
    public struct AudioFocusToken: Equatable {
        public let owner: String
        /// The `stateGeneration` captured at suspend time — release compares against the
        /// live counter to detect intervening user transport changes.
        public let generation: Int
        /// Whether the acquire actually took effect (paused, or ducked from a higher level).
        /// False ⇒ nothing to undo, so release is a clean no-op.
        public let didSuspend: Bool
        /// How the acquire suspended: paused the transport, or ducked the player volume.
        /// Release undoes the matching action (unpause vs. restore volume).
        public var mode: Mode = .pause
        /// For `mode == .duck`, the `volumePercent` in effect *before* the duck — restored
        /// verbatim on release. Nil for pause.
        public var previousVolumePercent: Int?
        /// For `mode == .duck`, the controller's `volumeGeneration` at the duck. A duck's restore
        /// is refused only when the listener set a level of their own since: a seek, a skip or
        /// a pause under a spoken summary used to strand the music at the ducked level for good,
        /// because those bumped `generation` (C1-11).
        public var volumeGeneration = 0

        public enum Mode: String, Equatable, Sendable { case pause, duck }
    }

    /// The single current audio-focus holder, if any. Last-writer-wins: a new
    /// `acquireAudioFocusSuspend` replaces any prior holder (the older token then releases
    /// as a no-op, since it's no longer `currentFocus`).
    @ObservationIgnored public var currentFocus: AudioFocusToken?

    /// The audio-focus token held by the `"capture"` owner (recording/dictation), if the
    /// `suspendForCapture()` wrapper is currently ducking. Backs the legacy
    /// `suspendedForCapture` flag.
    @ObservationIgnored public var captureToken: AudioFocusToken?
    /// True while a `suspendForCapture()` is actively ducking playback it paused. Kept as a
    /// computed shim over the capture token so existing call sites / tests are unchanged.
    private var suspendedForCapture: Bool { captureToken?.didSuspend == true }
    /// Builds a signed Subsonic stream URL for a song id. Injectable for tests;
    /// defaults to the configured Navidrome client.
    private let streamURLProvider: @MainActor (String) throws -> URL

    /// Annotate a stream request with where the track was played *from*.
    ///
    /// Subsonic servers ignore query parameters they don't know, so this rides along
    /// harmlessly — but it lands in the server's access log, which is the only place the
    /// provenance of a play can be recorded. Without it, "this track was played" is all
    /// anyone downstream can know: a track appearing in two playlists is indistinguishable
    /// between them, so any judgement about whether a *playlist* works has to be inferred
    /// from membership rather than observed.
    ///
    /// Deliberately coarse — kind and id, never a title. It is a log line, not telemetry:
    /// nothing here says anything a listening history doesn't already.
    public nonisolated static func annotate(_ url: URL, with source: QueueSource?) -> URL {
        guard let source,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var value = source.kind.rawValue
        if let id = source.id, !id.isEmpty { value += ":" + id }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "playedFrom", value: value)]
        return parts.url ?? url
    }

    /// Marks a stream request as a **prefetch** — audio fetched ahead of time so a track boundary
    /// is gap-free, which nobody has heard and may never hear.
    ///
    /// Without this a preload is indistinguishable from a play in the server's access log: same
    /// URL, same `playedFrom`, and it downloads the whole file, so anything counting plays from
    /// the log counts it as a complete listen. That was measurably corrupting the listening
    /// signal — two different tracks "completed" one second apart, which is a preload, not a
    /// listen. Subsonic servers ignore unknown query parameters, so this rides along harmlessly
    /// and lets the log tell the two apart.
    public nonisolated static func markPrefetch(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "prefetch" }
            + [URLQueryItem(name: "prefetch", value: "1")]
        return parts.url ?? url
    }

    /// The stream URL for `songID`, carrying the current queue's provenance.
    ///
    /// `startingAt` asks the server for the stream from that point (Subsonic `timeOffset`), which
    /// is the only way to reach a position in a transcode the server is still encoding — see
    /// `StreamSeek`. A natively-decodable track skips the transcode entirely, so it arrives
    /// byte-range seekable from the first play and never needs the offset dance at all.
    private func annotatedStreamURL(_ songID: String, startingAt offset: TimeInterval = 0) throws -> URL {
        // Only our own server is told where a play came from. A podcast enclosure is a third
        // party's URL and goes out exactly as its feed gave it: `playedFrom` named the
        // listener's playlist to every podcast host (C1-22). A file has no server at all.
        guard MediaKind(id: songID) == .libraryTrack else { return try streamURLProvider(songID) }
        let base = Self.annotate(try streamURLProvider(songID), with: queueSource)
        let suffix = queue.first { $0.id == songID }?.suffix
        return StreamSeek.streamURL(base, offset: offset,
                                    transcode: StreamSeek.needsTranscode(suffix: suffix))
    }

    public static let queueKey = "tonebox.navidrome.queue"
    public static let volumeKey = "tonebox.navidrome.volume"
    public static let repeatKey = "tonebox.navidrome.repeat"
    public static let shuffleKey = "tonebox.navidrome.shuffle"
    public static let autoplayKey = "tonebox.navidrome.autoplay"
    public static let loudnessKey = "tonebox.navidrome.loudness"
    public static let loudnessPreampKey = "tonebox.navidrome.loudnessPreamp"
    public static let crossfadeKey = "tonebox.navidrome.crossfade"
    public static let gaplessKey = "tonebox.navidrome.gapless"
    public static let gaplessWifiOnlyKey = "tonebox.navidrome.gaplessWifiOnly"
    public static let duckKey = "tonebox.navidrome.duckPercent"
    public static let stallTimeoutKey = "tonebox.navidrome.stallTimeout"
    /// Crash-recovery record for an active audio-focus duck: the player volume we lowered
    /// FROM, persisted the instant a duck is placed so a crash/force-quit while ducked can
    /// restore the user's level on next launch (mirrors `OutputVolumeController`). Only the
    /// duck case needs recovery — a pause is harmless across a relaunch (the queue restores
    /// paused anyway), but a stranded low *volume* would silently mis-play every future track.
    public static let activeSuspendVolumeKey = "tonebox.navidrome.audioFocus.pendingVolume"

    /// Where the queue + volume persist. Production uses `.standard`; under XCTest
    /// it defaults to an isolated suite so tests can NEVER pollute the real app's
    /// stored queue/volume (which once restored a phantom test track on launch).
    public let defaults: UserDefaults

    /// The persistence store to use when none is injected: the probe suite under a
    /// `-baton.defaultsSuite` launch, an isolated suite under XCTest, `.standard` otherwise.
    ///
    /// `redirect` is a parameter only so a test can resolve the probe branch without being
    /// launched as a probe; every caller in the app takes the default.
    public static func defaultStore(environment: BatonEnvironment = .current,
                                    redirect: BatonStorage.Redirect = BatonStorage.current) -> UserDefaults {
        // A probe launch outranks both cases below, and it has to: the whole point of one is that
        // the shipping app runs normally against throwaway storage. Without this line a probe
        // inherited the owner's saved queue, playhead and volume, and every `persistQueue()` wrote
        // back over them (M-F1).
        if redirect.isActive { return BatonStorage.resolvedDefaults(for: redirect) }
        guard environment.isTesting else { return .standard }
        // A unique suite per instance under test: persisted queue / now-playing state must never
        // leak between tests that each build their own controller or MusicModel (a shared suite let
        // one test's seeded queue restore into the next, e.g. "seek with nothing playing"). Tests
        // that deliberately verify cross-instance restore inject a shared `defaults:`.
        return ThrowawayDefaults.make("music")   // removed at exit
    }

    /// The URL to DOWNLOAD a track for offline use: the original file for a library track
    /// (download.view, no transcode), or the enclosure URL for a podcast episode.
    @MainActor
    public static func resolveDownloadURL(songID: String) throws -> URL {
        if MediaKind(id: songID) == .podcastEpisode, let url = URL(string: songID) {
            return url // podcast episode — its id IS the enclosure URL
        }
        return try NavidromeConfig.makeClient().downloadURL(songID: songID)
    }

    /// The "prefer downloads / play only offline" toggle (Settings + Downloads screen).
    public static let offlineModeKey = "baton.music.offlineMode"
    /// Where `isOfflineMode` reads the toggle. A seam so a test can flip it in a throwaway
    /// suite: in the app-hosted Mac tests `BatonStorage.defaults` is the owner's real
    /// `io.tonebox.baton` domain, which a test once wrote and cleared (2026-10-22).
    public nonisolated(unsafe) static var offlineModeDefaults: UserDefaults = BatonStorage.defaults
    public static var isOfflineMode: Bool { offlineModeDefaults.bool(forKey: offlineModeKey) }

    /// Resolves a queue item's `id` to a playable URL. Handles three cases: an offline
    /// download, a client-side podcast episode (whose id *is* its absolute enclosure URL — see
    /// `PodcastEpisode.asSong`), and the normal case of a Subsonic media id streamed from the
    /// server. Static + isolated so it's unit-testable without a live server.
    public static func resolveStreamURL(songID: String) throws -> URL {
        // Prefer an offline download when present.
        if let local = MusicDownloadStore.shared.localURL(for: songID) { return local }
        // Content that already lives on this device (the bundled demo library) carries
        // its own file URL as its id. It plays with no server and is exempt from the
        // offline-mode check below, since it is by definition available offline.
        if MediaKind(id: songID) == .localFile, let url = URL(string: songID) { return url }
        // Offline mode: never fall back to streaming — only downloaded content plays. Without
        // this the shipped toggle did nothing and Baton streamed anyway.
        if isOfflineMode {
            throw NavidromeError.transport("Offline mode is on: this track isn't downloaded.")
        }
        // A podcast episode carries its enclosure URL as its id — play it directly.
        if MediaKind(id: songID) == .podcastEpisode, let url = URL(string: songID) {
            return url
        }
        // Otherwise it's a Subsonic media id — stream from the configured server, capped
        // for the network in use. The cap has been supported by the client since it was
        // written and passed by nobody, so a phone on cellular streamed at the server's
        // default bitrate.
        return try NavidromeConfig.makeClient().streamURL(
            songID: songID,
            maxBitRate: NetworkReachability.shared.streamQuality.maxBitRate
        )
    }

    public init(
        streamURLProvider: @escaping @MainActor (String) throws -> URL = { songID in
            try StreamingPlaybackController.resolveStreamURL(songID: songID)
        },
        coverArtURLProvider: @escaping @MainActor (String) -> URL? = { songID in
            // A podcast enclosure URL has no derivable cover art — skip the (bogus) server
            // lookup so now-playing falls back to a placeholder rather than a broken request.
            // Neither a podcast enclosure URL nor a local file URL has derivable server
            // cover art — skip the (bogus) lookup so now-playing falls back cleanly.
            if MediaKind(id: songID) != .libraryTrack { return nil }
            return (try? NavidromeConfig.makeClient())?.coverArtURL(id: songID, size: 600)
        },
        environment: BatonEnvironment = .current,
        defaults: UserDefaults? = nil,
        systemNowPlaying: Bool? = nil,
        gaplessCache: MusicGaplessCache? = nil,
        gaplessPrefetchDownloader: (@MainActor (URL, String) async -> URL?)? = nil,
        networkIsMetered: (@MainActor () -> Bool)? = nil
    ) {
        self.networkIsMetered = networkIsMetered ?? { NetworkReachability.shared.isMetered }
        self.streamURLProvider = streamURLProvider
        self.coverArtURLProvider = coverArtURLProvider
        // Environment decides the persistence store + whether to touch system Now Playing, unless a
        // caller injects them explicitly (tests do, to share/verify a specific store).
        self.defaults = defaults ?? Self.defaultStore(environment: environment)
        self.systemNowPlaying = systemNowPlaying ?? !environment.isTesting
        let defaults = self.defaults // the resolved, non-optional store for the settings reads below
        let cache = gaplessCache ?? MusicGaplessCache()
        let downloader: @MainActor (URL, String) async -> URL? = gaplessPrefetchDownloader ?? { streamURL, songID in
            // Stream the (transcoded) next track to the ephemeral prefetch cache so the
            // boundary can hand off from a local file — zero-gap even for streams.
            // Treat a non-HTTP or error response as failure (was `?? true`),
            // so an error page never gets cached and handed to the gapless boundary.
            var prefetchRequest = URLRequest(url: streamURL)
            for (name, value) in NavidromeConfig.customHeaders(for: streamURL) {
                prefetchRequest.setValue(value, forHTTPHeaderField: name)
            }
            guard let (temp, response) = try? await URLSession.shared.download(for: prefetchRequest) else { return nil }
            // An error response is still downloaded to a temporary file, which was left behind (C1-21).
            guard (response as? HTTPURLResponse).map({ (200 ..< 300).contains($0.statusCode) }) ?? false else {
                try? FileManager.default.removeItem(at: temp)
                return nil
            }
            // MPL integrity check (docs/plan-ios-app.md): a Subsonic error-as-200 envelope or a
            // truncated transcode must never reach the gapless boundary — a poisoned prefetch
            // hot-swaps into the queue and plays as silence at full duration.
            guard (try? AudioResponseValidator.validate(
                fileAt: temp, response: response, songId: songID,
                logger: Logger(subsystem: "io.tonebox.baton", category: "GaplessPrefetch")
            )) != nil else {
                try? FileManager.default.removeItem(at: temp)
                return nil
            }
            return cache.store(tempFile: temp, songID: songID)
        }
        self.gaplessPrefetcher = GaplessPrefetcher(cache: cache, downloader: downloader)
        if let stored = defaults.object(forKey: Self.volumeKey) as? Int {
            volumePercent = stored
        }
        if let raw = defaults.string(forKey: Self.repeatKey), let mode = RepeatMode(rawValue: raw) {
            repeatMode = mode
        }
        isShuffled = defaults.bool(forKey: Self.shuffleKey)
        autoplayEnabled = defaults.bool(forKey: Self.autoplayKey)
        if let raw = defaults.string(forKey: Self.loudnessKey), let mode = LoudnessMode(rawValue: raw) {
            loudnessMode = mode
        }
        loudnessPreampDB = defaults.object(forKey: Self.loudnessPreampKey) as? Double ?? 0
        crossfadeSeconds = defaults.object(forKey: Self.crossfadeKey) as? Double ?? 0
        // `object(forKey:) == nil` is the "never touched this" signal — `bool(forKey:)` can't
        // tell a never-set key from a stored `false`, and both must mean different things now
        // that the default is on: a fresh install gets gapless; someone who explicitly turned
        // it off keeps it off.
        gaplessEnabled = defaults.object(forKey: Self.gaplessKey) as? Bool ?? true
        spokenRate = SpokenPlaybackOptions.clampRate(Float(defaults.object(forKey: Self.spokenRateKey) as? Double ?? 1))
        gaplessPrefetchWifiOnly = defaults.bool(forKey: Self.gaplessWifiOnlyKey)
        duckPercent = defaults.object(forKey: Self.duckKey) as? Int ?? 20
        stallTimeoutSeconds = defaults.object(forKey: Self.stallTimeoutKey) as? Double ?? Self.defaultStallTimeout
        // Wire before the first level push, so the deck is already answering for itself when
        // it receives one.
        wireAVDeck()
        avDeck.setStallTimeout(stallTimeoutSeconds)
        applyVolume()
        configureNowPlaying()
        // If a prior run crashed while ducked for audio focus, restore the stranded volume.
        recoverStuckDuckFromPreviousSession()
        // A chapter or reading given a new voice is heard in it now. Posted on
        // the main actor by `ClippingStore`, which is main-actor isolated.
        audioReplacedObserver = NotificationCenter.default.addObserver(
            forName: ClippingStore.audioReplaced, object: nil, queue: nil
        ) { [weak self] note in
            guard let replacement = note.userInfo?[ClippingStore.audioReplacementKey] as? ClippingStore.AudioReplacement
            else { return }
            let clippings = note.object as? ClippingStore
            MainActor.assumeIsolated { self?.audioReplaced(replacement, clippings: clippings) }
        }
    }

    @ObservationIgnored private var audioReplacedObserver: NSObjectProtocol?

    // Radio-awareness hooks for media-key / Now Playing remote commands. Wired by MusicModel; nil
    // (no-op) in tests / when radio isn't used. Stored here because extensions can't hold stored
    // properties — the routing logic lives in StreamingPlaybackController+RemoteCommands.swift.
    //
    @ObservationIgnored public var radioIsOnAir: (@MainActor () -> Bool)?
    @ObservationIgnored public var radioRemote: RadioRemote?
    /// The Sound Machine while it plays; see `NowPlayingStandIn`.
    @ObservationIgnored public var nowPlayingStandIn: NowPlayingStandIn? {
        didSet { pushNowPlaying() }
    }

    /// Wires the macOS Now Playing remote commands to the transport (once).
    private func configureNowPlaying() {
        guard systemNowPlaying else { return }
        nowPlayingCenter.configure(.init(
            play: { [weak self] in self?.handleRemotePlay() },
            pause: { [weak self] in self?.handleRemotePause() },
            toggle: { [weak self] in self?.handleRemoteToggle() },
            next: { [weak self] in self?.handleRemoteNext() },
            previous: { [weak self] in self?.handleRemotePrevious() },
            seek: { [weak self] in self?.handleRemoteSeek(to: $0) },
            // ±15s. Offered per item in `pushNowPlaying` — a song does not want them.
            skip: { [weak self] delta in
                guard let self else { return }
                handleRemoteSeek(to: max(0, min(duration, currentTime + delta)))
            },
            // Read when pressed: the app supplies them after the player is made, which is
            // after this runs. The engine has no opinion about what "liked" means; the
            // library store does.
            toggleLike: { [weak self] in self?.remoteLikeHandler?() },
            ban: { [weak self] in self?.remoteBanHandler?() }
        ))
        refreshRemoteRatingCommands()
    }

    /// Like / ban / liked-state, supplied by the app because the engine does not know what
    /// a "like" is. Absent on a host that has no library (the Watch, tests), and the OS
    /// then simply does not draw the buttons.
    public var remoteLikeHandler: (() -> Void)? { didSet { refreshRemoteRatingCommands() } }
    public var remoteBanHandler: (() -> Void)? { didSet { refreshRemoteRatingCommands() } }

    /// Offers Like and Never Play in Radio while, and only while, the app can act on them.
    private func refreshRemoteRatingCommands() {
        guard systemNowPlaying else { return }
        nowPlayingCenter.setRatingCommandsEnabled(like: remoteLikeHandler != nil, ban: remoteBanHandler != nil)
    }
    public var remoteIsLiked: ((NavidromeSong) -> Bool)?

    /// Cached Now Playing artwork URL, resolved once per cover id, so a pause or a seek
    /// pushes the same URL rather than rebuilding one. The salt inside it used to change on
    /// every build, which made the OS refetch the same image each push; since an internal task it is
    /// stable per server, and this cache now just saves the rebuild.
    private var nowPlayingCoverID: String?
    private var nowPlayingDirectArt: URL?
    private var nowPlayingCoverURL: URL?
    /// A resume offset to apply once the current item is ready (duration known). Set at track
    /// start from `resumeOffsetProvider`, consumed by the first meaningful clock tick.
    private var pendingResumeOffset: TimeInterval?
    /// The `currentTime` at the last progress save, so `onProgressUpdate` fires ~every 5 s.
    private var lastProgressSaveTime: TimeInterval = 0
    /// The `currentTime` at the last queue persist, so the playhead is saved ~every 15 s.
    private var lastQueuePersistTime: TimeInterval = 0
    /// Whether the loaded item's track-start side effects have fired. A restored queue
    /// loads paused (no start), so the first `resume()` must fire them.
    private var startNotifiedForCurrentItem = false

    /// Take the output back from an internet-radio station, if one is on the air.
    ///
    /// A station plays on its own engine, which none of the transport verbs here can reach —
    /// pausing or loading the library player does nothing to it, so without this the two
    /// simply overlap. Every entrance to library audio calls it for the same reason
    /// `notifyTrackStarted` is one function: hang the rule off one entrance and you get what
    /// this replaced, where the Mac stopped the station and the phone played both at once.
    ///
    /// A no-op until `InternetRadioStore.bind(to:)` connects the two, so a host without radio
    /// (and every test that doesn't ask for it) is unaffected.
    func stopOnAirStation() {
        guard radioIsOnAir?() == true else { return }
        radioRemote?.pause() // the radio's pause is "leave the air" — a live stream has no place to hold
    }

    /// Notifies listeners a track began and arms its resume offset (podcasts). Call in place of
    /// `onTrackStarted?(song)` so every start path resumes + logs identically.
    private func notifyTrackStarted(_ song: NavidromeSong) {
        stopOnAirStation() // a library track is now audible; a station can't share the speakers with it
        currentTrackStartedAt = Date()
        startNotifiedForCurrentItem = true
        onTrackStarted?(song)
        pendingResumeOffset = resumeOffsetProvider?(song)
        lastProgressSaveTime = 0
    }

    /// Publishes the current track + transport state to macOS Now Playing.
    private func pushNowPlaying() {
        guard systemNowPlaying else { return }
        if let standIn = activeStandIn {
            nowPlayingCenter.updateStandIn(title: standIn.title, subtitle: standIn.subtitle,
                                           startedAt: standIn.startedAt, endsAt: standIn.endsAt)
            return
        }
        let coverID = nowPlaying?.coverArtID
        let directArt = nowPlaying?.artworkURL
        // Recompute the artwork URL when either the Subsonic cover id or the direct art URL
        // (podcasts) changes. Podcast episodes all carry a nil coverID, so keying only on that
        // would leave the lock-screen art stuck on the first episode.
        if coverID != nowPlayingCoverID || directArt != nowPlayingDirectArt {
            nowPlayingCoverID = coverID
            nowPlayingDirectArt = directArt
            nowPlayingCoverURL = directArt ?? coverID.flatMap { coverArtURLProvider($0) }
        }
        let isPodcast = nowPlaying?.isPodcastEpisode == true
        nowPlayingCenter.update(
            song: nowPlaying,
            isPlaying: isPlaying,
            currentTime: currentTime,
            duration: duration,
            artworkURL: nowPlayingCoverURL,
            // The real rate. A 1.5× episode published as 1.0 made the OS advance its own
            // clock too slowly, so the lock screen fell further behind the audio the
            // longer the episode ran.
            rate: playbackRate,
            offersSkip: isPodcast,
            isLiked: nowPlaying.map { remoteIsLiked?($0) ?? false } ?? false
        )
    }

    // MARK: - Transport

    /// Replaces the queue with `songs` and starts playing from `index`. `source`
    /// records where the queue came from (playlist/album/radio) for the UI.
    /// Start these songs shuffled, and leave the player *in* shuffle.
    ///
    /// Every "Shuffle" button in both apps used to call `play(songs.shuffled())` and stop
    /// there. That plays a shuffled queue, but shuffle mode stays off — so the transport's
    /// own shuffle control sits reading "Shuffle off" over music that is plainly not in
    /// order, and the fixed shuffled list, not shuffle, decides what comes next. Reported
    /// as "the shuffle button does not change the visual state when you click it".
    ///
    /// It lives here rather than as two lines at each call site because there were nine of
    /// them across the two apps, and the tenth would have been written the old way.
    ///
    /// The collection's own order is kept as the order to return to, so turning shuffle off
    /// later puts the album back in album order around the current track. It used to keep the
    /// shuffled list there (shuffle was switched on *after* the shuffled queue loaded), so
    /// "un-shuffling" left the music in a random order.
    public func playShuffled(_ songs: [NavidromeSong], source: QueueSource? = nil) {
        guard !songs.isEmpty else { return }
        let order = Array(songs.indices).shuffled()
        play(order.map { songs[$0] }, source: source)   // a new queue: shuffle mode starts off
        orderBeforeShuffle = songs
        shuffleOrigin = order
        isShuffled = true
        defaults.set(true, forKey: Self.shuffleKey)
        persistQueue()
    }

    /// Whether this collection is the one in the player *and* it is shuffling: what a Shuffle
    /// button beside a collection's Play lights up for. Lighting it for shuffle
    /// mode alone lit every collection's Shuffle while something else shuffled.
    public func isShuffling(_ source: QueueSource) -> Bool {
        isShuffled && collectionState(source).isLoaded
    }

    /// What the **Shuffle button next to Play** does: press to shuffle, press again to
    /// stop shuffling. The button is lit by `isShuffling(source)`.
    ///
    /// Distinct from `playShuffled`, which only ever turns shuffle on and is right for a
    /// context-menu "Shuffle" — a menu item that silently un-shuffles would be a surprise.
    /// This one is for a button that *shows* whether shuffle is on: once it lights up, the
    /// only thing pressing it can reasonably mean is "stop".
    /// - this collection is shuffling (the button is lit): shuffle off **in place**. The
    ///   queue un-shuffles around the current track and the music keeps going.
    /// - anything else (not lit): this collection starts shuffled, shuffle mode on. That
    ///   includes shuffle mode being on for some other queue: Shuffle starts shuffled, it
    ///   never starts a collection in order (made the rule one rule: Play starts
    ///   in order, Shuffle starts shuffled).
    ///
    /// The middle case is the whole point of the asymmetry. Restarting on the way *off*
    /// means that three tracks into a shuffled album, pressing Shuffle to stop shuffling
    /// throws you back to track one — which is not what anyone means by that press.
    /// `toggleShuffle` already restores the original order while keeping the current
    /// track, so un-shuffling in place is behaviour that exists and is tested; this only
    /// has to decline to restart.
    public func playShuffleToggling(_ songs: [NavidromeSong], source: QueueSource? = nil) {
        if let source, isShuffling(source) {
            toggleShuffle()                              // off in place; the music keeps going
            return
        }
        playShuffled(songs, source: source)
    }

    /// Play starts in order. A new queue arrives in the order it was given, so
    /// shuffle mode goes off with it: it used to stay on, and the transport read "Shuffle on"
    /// over an album playing track by track, then "un-shuffled" it into whatever older
    /// queue `orderBeforeShuffle` still held. `playShuffled` is the way to start shuffled.
    ///
    /// `keepingShuffleMode` is for a queue that is not a fresh start: a queue handed off from
    /// another device arrives in the order that device was playing, and the listener's shuffle
    /// setting is left as it was (the Subsonic play queue carries no shuffle state to adopt).
    /// With it the order is taken as given, and there is no earlier order to restore.
    public func play(_ songs: [NavidromeSong], startAt index: Int = 0, source: QueueSource? = nil,
                     keepingShuffleMode: Bool = false) {
        cancelCrossfade()
        guard !songs.isEmpty else { return }
        bumpStateGeneration()
        cancelContinuation()
        orderBeforeShuffle = nil
        if isShuffled, !keepingShuffleMode {
            isShuffled = false
            defaults.set(false, forKey: Self.shuffleKey)
        }
        queue = songs
        currentIndex = max(0, min(index, songs.count - 1))
        queueSource = source
        queueSourceSongIDs = source == nil ? nil : Set(songs.map(\.id))
        loadCurrent(autoplay: true)
        persistQueue()
    }

    /// Appends `songs` to the queue. If nothing is playing, starts playback at the
    /// first newly-added track.
    public func enqueue(_ songs: [NavidromeSong]) {
        guard !songs.isEmpty else { return }
        let wasEmpty = queue.isEmpty
        let firstNew = queue.count
        queue.append(contentsOf: songs)
        // Shuffle stays as it was; the added songs also join the order shuffle returns to,
        // or turning shuffle off would drop them.
        noteAppendedWhileShuffled(songs)
        if wasEmpty {
            currentIndex = firstNew
            loadCurrent(autoplay: true)
        } else {
            preloadGaplessNextIfNeeded() // appended tracks may become the gapless "next"
        }
        persistQueue()
        postToast("Added \(songs.count) to queue", symbol: "text.append")
    }

    /// Inserts `songs` immediately after the current track so they play next (true
    /// "Play Next"), rather than at the end of the queue like `enqueue`. Starts
    /// playback if the queue was empty.
    public func playNext(_ songs: [NavidromeSong]) {
        guard !songs.isEmpty else { return }
        guard !queue.isEmpty else { enqueue(songs); return }
        // During an end-of-track crossfade the track being blended in is, to the listener,
        // already the one playing; what plays next goes after it (C1-8).
        let playing = crossfadeTargetIndex ?? currentIndex
        let slot = min(playing + 1, queue.count)
        // In the order shuffle returns to, after the copy of the current track that is
        // playing, found by position: by id it was the first copy.
        let anchor = shuffleOriginIsValid && queue.indices.contains(playing) ? shuffleOrigin?[playing] : nil
        queue.insert(contentsOf: songs, at: slot)
        if var original = orderBeforeShuffle {
            if let anchor, var origin = shuffleOrigin {
                original.insert(contentsOf: songs, at: anchor + 1)
                origin = origin.map { $0 > anchor ? $0 + songs.count : $0 }
                origin.insert(contentsOf: Array(anchor + 1 ... anchor + songs.count), at: slot)
                orderBeforeShuffle = original
                shuffleOrigin = origin
            } else if queue.indices.contains(playing),
                      let at = original.firstIndex(where: { $0.id == queue[playing].id }) {
                original.insert(contentsOf: songs, at: at + 1)
                orderBeforeShuffle = original
            }
        }
        preloadGaplessNextIfNeeded() // these become the immediate gapless "next"
        persistQueue()
        postToast("\(songs.count) playing next", symbol: "text.line.first.and.arrowtriangle.forward")
    }

    public func resume() {
        guard nowPlaying != nil else { return }
        // Resuming mid-track doesn't start a track, so it misses `notifyTrackStarted` — and a
        // play button that isn't radio-aware (the phone's mini player, `music_resume` over MCP)
        // lands here while a station is on the air.
        stopOnAirStation()
        bumpStateGeneration()
        releaseHeldWakeLevel() // a gentle alarm's rise stopped by Pause: back to the person's volume
        resetFade() // in case we were paused mid sleep-timer fade
        // Parked at the end, or nothing left to resume: reload the current track from the
        // top rather than telling a deck to carry on with a track it has finished.
        //
        // The second half of that question is AVPlayer's alone: `AVQueuePlayer` *drains* its
        // current item when a track (or the whole queue) plays to its end, so its
        // `currentItem` becomes nil and `play()` would do nothing (the "waiting to play — no
        // item" state). It is also nil right after a restore that failed to buffer. The
        // engine has no such state, and its deck is deliberately empty of items either way.
        if TrackBoundary.isAtEnd(currentTime: currentTime, duration: duration)
            || (!engineOwnsPlayback && !avDeck.hasCurrentItem) {
            reloadOnResume = false
            loadCurrent(autoplay: true)
            return
        }
        // A track whose load failed, or whose retry a pause called off, has no item that can
        // play: resuming the deck showed Playing over silence. Load it again at the playhead,
        // as Retry does (C1-17).
        if reloadOnResume || stateIsError {
            reloadOnResume = false
            sameTrackRetries = 0
            if currentTime > 1 { pendingSeek = currentTime }
            state = .loading
            loadCurrent(autoplay: true, isRetry: true)
            return
        }
        admitPlayback()
        activeDeck.resume()
        state = .playing
        // First play of a restored (loaded-paused) item: fire the track-start side effects
        // (history / "now playing") and stamp the scrobble timestamp now, so a restored
        // track doesn't scrobble against app-launch time.
        if !startNotifiedForCurrentItem, let song = nowPlaying {
            notifyTrackStarted(song)
        }
        // Gapless: a resume from paused (notably a restored-on-launch queue, which loads
        // paused and so skipped the preload) must buffer the next track now, or the first
        // boundary after pressing play would fall back to a reload (gap).
        preloadGaplessNextIfNeeded()
        pushNowPlaying()
    }

    public func pause() {
        // A gentle alarm's rise ends with the music it was raising (Stop or Snooze pause it),
        // at the level it had reached: raising it now would sound through the pause's fade.
        endWakeRampHoldingLevel()
        let canSavePlace = !isCrossfading
        bumpStateGeneration()
        pauseInternal()
        if canSavePlace { saveProgressWhereHalted() }
        onPause?()
    }

    /// Pauses without bumping the intervention counter — used by the audio-focus
    /// suspend path, which pauses playback *for* an owner and must not have its own
    /// pause read back as user intervention. `pause()` is the user-facing wrapper.
    public func pauseInternal() {
        cancelCrossfade()
        // Each deck shapes its own pause fade — the host used to run a transport ramp of
        // its own on top of the AVPlayer, and skip it for the engine, which is why this verb
        // was written twice.
        activeDeck.pause()
        // `.loading` is a same-track retry waiting out its backoff. The pause calls the retry
        // off, so leaving `.loading` showed a spinner over a paused player for good (C1-17).
        if state == .loading { reloadOnResume = true }
        if state == .playing || state == .loading { state = .paused }
        pushNowPlaying()
        persistQueue() // capture the playhead where the user paused
    }

    /// Set when a pause landed during a retry backoff: nothing playable is loaded, so Play has
    /// to load the track rather than resume the deck.
    @ObservationIgnored private var reloadOnResume = false
    private var stateIsError: Bool { if case .error = state { true } else { false } }

    /// Relinquish output before a received song starts. Ordinary Pause retains its fade.
    public func pauseForPlaybackHandoff() {
        outputRelinquished = true
        bumpStateGeneration()
        cancelCrossfade()
        activeDeck.pauseImmediately()
        if state == .playing || state == .loading { state = .paused }
        pushNowPlaying()
        persistQueue()
        onPause?()
    }

    /// Persist the queue + playhead immediately (called on app termination).
    public func persistNow() { persistQueue() }

    /// Stops playback cleanly (keeps the queue so it can be restarted / persisted).
    public func stop() {
        endWakeRampHoldingLevel()
        if !isCrossfading { saveProgressWhereHalted() }
        bumpStateGeneration()
        cancelCrossfade()
        activeDeck.stop()
        engineOwnsPlayback = false // a later resume() re-routes via loadCurrent
        cancelGaplessPrefetch() // don't keep downloading a "next" track after Stop
        cancelContinuation()
        state = .idle
        currentTime = 0
        isBuffering = false
        persistQueue()
        pushNowPlaying()
        onStop?()
    }

    /// Empties the queue and stops. Clears the persisted queue and Now Playing.
    public func clearQueue() {
        cancelCrossfade()
        cancelGaplessPrefetch()
        cancelContinuation()
        queue = []
        currentIndex = 0
        orderBeforeShuffle = nil
        queueSource = nil
        queueSourceSongIDs = nil
        if engineOwnsPlayback {
            engineDeck?.stop()
            engineOwnsPlayback = false
        }
        avDeck.clear()
        state = .idle
        currentTime = 0
        duration = 0
        isBuffering = false
        persistQueue()
        pushNowPlaying()
    }

    /// Advances to the next track. Wraps when repeat is on, stops otherwise.
    public func next() {
        cancelCrossfade()
        guard !queue.isEmpty else { return }
        // A manual next is the skip signal — the single most informative thing a listener
        // does without being asked.
        pendingEventReason = .skipped
        bumpStateGeneration()
        // `.loading` is a retry that was going to play (C1-23); only a playing track can blend.
        let wasPlaying = state == .playing || state == .loading
        switch Self.onManualNext(current: currentIndex, count: queue.count, repeatMode: repeatMode) {
        case let .play(idx):
            // Blend the audio, but only when already playing — a skip while paused has
            // nothing to fade from. The transport still advances synchronously inside
            // `beginSkipBlend`, so observers never see a stale track.
            if state == .playing, beginSkipBlend(to: idx) { return }
            currentIndex = idx
            loadCurrent(autoplay: wasPlaying)
            persistQueue()
        case .replay:
            loadCurrent(autoplay: wasPlaying)
        case .stop:
            stop()
        }
    }

    /// Advance to `index` immediately, then blend the audio across
    /// `Crossfade.manualSkipSeconds` instead of cutting.
    ///
    /// Order matters: every observable property moves *first*, so `nowPlaying`, the UI and
    /// `music_next` are correct the moment the call returns. Only the audio lags, by a third
    /// of a second, under the cover of the fade. The ramp holds the outgoing track at full
    /// volume until the incoming stream is audible, so this never fades into silence.
    ///
    /// Returns false when no blend can be set up (no stream URL, a podcast, or a fade already
    /// running), leaving the caller to do the ordinary hard-cut load.
    @discardableResult
    private func beginSkipBlend(to index: Int) -> Bool {
        // Not on the engine deck. This blend is AVPlayer machinery end to end — it advances
        // the transport synchronously and then crossfades between two AVPlayer instances.
        // With the engine owning playback those players are silent, so pressing Next moved
        // every observable property to the next track while the engine carried on rendering
        // the old one, and the playhead oscillated between the two clocks. Returning false
        // sends the caller down `loadCurrent`, which is the only path that reaches the deck.
        //
        // This guarded on *attachment* (`engineDeck == nil`), not ownership — so once a deck
        // existed at all (Mac: at launch with the toggle on; iPhone: after the first library
        // stream), Next hard-cut for media the engine never renders. Downloads are the case
        // that lost something real: a library id served from a `file://` URL, which the deck
        // refuses and AVPlayer blended perfectly well before. (Podcasts did not — the
        // `isPodcastEpisode` guard below has always refused those on its own.)
        guard !engineOwnsPlayback else { return false }
        guard queue.indices.contains(index), !isCrossfading,
              nowPlaying?.isPodcastEpisode != true,
              let url = try? annotatedStreamURL(queue[index].id) else { return false }
        // The other half of the real worry: the *incoming* track. Blending into an AVPlayer
        // item for a track that belongs on the deck would leave the wrong renderer playing
        // it — ownership is decided at load, and this blend loads its own item.
        if engineDeck != nil, EngineDeckBridge.canPlay(songID: queue[index].id, url: url) {
            return false
        }

        let targetIn = Float(volumePercent) / 100 * wakeEnvelope
            * Self.normalizationGain(for: queue[index], mode: loudnessMode, preampDB: loudnessPreampDB)

        isCrossfading = true
        didHandleEnd = true // the outgoing track is being abandoned, not completed

        // The synchronous advance — before the ramp starts, so nothing can observe a stale index.
        currentIndex = index
        skipBlendTarget = index
        pendingSeek = nil // a retry's parked place belongs to the outgoing track
        // The look-ahead queued behind the outgoing track named the old "next". Usually that is
        // the very item this skip just made current: left queued, the outgoing track would roll
        // into it at its own end and the item would play a second time, and a later end would
        // reconcile onto it as if it were still next. Drop it now; `finishCrossfade`
        // preloads the real next once the incoming player is the main one.
        preloadGaplessNextIfNeeded()
        // The listening record closes with the logical advance, not with the audio ramp: this is
        // the moment the outgoing track was left. `finishCrossfade` also rotates, which is then a
        // no-op — the accumulator is already zero. A manual skip takes this path, so most track
        // changes land here rather than in `loadCurrent`.
        rotateListenRecord(to: queue[index])
        currentTime = 0
        // The deck publishes `streamStartOffset + its clock`, and the promotion clears that
        // offset — the incoming stream starts at the track's top, so an offset left over
        // from the outgoing track's `timeOffset` load would be re-added to the new clock.
        lastClockSample = nil
        duration = Double(queue[index].duration ?? 0)
        scrobbledCurrent = false
        notifyTrackStarted(queue[index])
        pushNowPlaying()
        persistQueue()

        admitPlayback()
        avDeck.beginCrossfade(
            into: queue[index], url: url, targetIn: targetIn,
            duration: Crossfade.manualSkipSeconds, steps: 12, rate: effectiveRate(for: queue[index])
        ) { [weak self] in
            self?.finishCrossfade(to: index, alreadyAdvanced: true)
        }
        return true
    }


    /// Cycle repeat off → all → one → off. Persisted.
    public func cycleRepeat() {
        repeatMode = switch repeatMode {
        case .off: .all
        case .all: .one
        case .one: .off
        }
        defaults.set(repeatMode.rawValue, forKey: Self.repeatKey)
    }

    /// Toggle shuffle. Turning on keeps the current track first and shuffles the
    /// rest (saving the prior order); turning off restores that order.
    public func toggleShuffle() {
        let current = nowPlaying
        if isShuffled {
            // Land on the same copy of the current track by position when it is known.
            let landing = shuffleOriginIsValid && queue.indices.contains(currentIndex)
                ? shuffleOrigin?[currentIndex] : nil
            if let original = orderBeforeShuffle { queue = original }
            orderBeforeShuffle = nil
            isShuffled = false
            if let landing, queue.indices.contains(landing) {
                currentIndex = landing
            } else if let current, let idx = queue.firstIndex(where: { $0.id == current.id }) {
                currentIndex = idx
            }
        } else {
            let original = queue
            var rest = Array(original.indices)
            let playing = current == nil ? nil : rest.firstIndex(of: currentIndex)
            if let playing { rest.remove(at: playing) }
            rest.shuffle()
            let order = (playing == nil ? [] : [currentIndex]) + rest
            queue = order.map { original[$0] }
            orderBeforeShuffle = original
            shuffleOrigin = order
            isShuffled = true
            if current != nil { currentIndex = 0 }
        }
        defaults.set(isShuffled, forKey: Self.shuffleKey)
        preloadGaplessNextIfNeeded() // (un)shuffle changed the track order
        persistQueue()
    }

    /// Jumps to a specific queue index and plays it.
    public func jump(to index: Int) {
        cancelCrossfade()
        guard queue.indices.contains(index) else { return }
        bumpStateGeneration()
        currentIndex = index
        loadCurrent(autoplay: true)
        persistQueue()
    }

    /// Reorders the queue (drag-and-drop), keeping the current track selected.
    public func moveQueueItem(from source: IndexSet, to destination: Int) {
        // Permute *indices*, then map the queue through them, so the current row can be
        // followed by where it went rather than looked up by id. The id lookup found the
        // first copy, so reordering around a song queued twice moved the highlight onto the
        // other copy. Same reason `removeFromQueue` counts positions.
        //
        // SwiftUI's move(fromOffsets:toOffset:) semantics: destination indexes the
        // PRE-removal array.
        let moving = source.sorted().filter { queue.indices.contains($0) }
        let before = queue.indices.prefix(destination).filter { !source.contains($0) }
        let after = queue.indices.dropFirst(destination).filter { !source.contains($0) }
        let order = Array(before) + moving + Array(after)
        if shuffleOriginIsValid, let origin = shuffleOrigin { shuffleOrigin = order.map { origin[$0] } }
        queue = order.map { queue[$0] }
        if let landed = order.firstIndex(of: currentIndex) {
            currentIndex = landed
        }
        preloadGaplessNextIfNeeded() // reorder may have changed which track is next
        persistQueue()
    }

    /// Removes tracks from the queue, keeping the current track selected (or
    /// stopping cleanly if the current track was removed).
    public func removeFromQueue(at offsets: IndexSet) {
        cancelCrossfade()
        let current = nowPlaying
        let removingCurrent = offsets.contains(currentIndex)
        forgetRemovedWhileShuffled(offsets)
        // Foundation-only removal (SwiftUI's remove(atOffsets:) linked by accident
        // through the app targets; this package must stand without UI frameworks).
        for index in offsets.sorted(by: >) where queue.indices.contains(index) {
            queue.remove(at: index)
        }
        if current != nil, !removingCurrent {
            // Count what was removed *before* this row rather than searching for the id.
            // A queue is the one list where the same song legitimately appears twice — "Play
            // Next" on something already queued does it — and `firstIndex(where: id ==)`
            // returns the first copy, so playing the second one and deleting an earlier row
            // re-anchored playback onto the wrong copy: the highlight jumped backwards and
            // the next track changed. Position is what actually moved, so count positions.
            let removedBeforeCurrent = offsets.filter { $0 < currentIndex }.count
            currentIndex = min(max(0, currentIndex - removedBeforeCurrent), max(0, queue.count - 1))
            preloadGaplessNextIfNeeded() // removed a queued track — the next may have changed
        } else if removingCurrent {
            // Land on the current track's successor: subtract the items removed BEFORE the
            // current index, else a multi-select spanning items before AND at the current
            // track skips past the intended next track.
            let removedBeforeCurrent = offsets.filter { $0 < currentIndex }.count
            currentIndex = min(max(0, currentIndex - removedBeforeCurrent), max(0, queue.count - 1))
            if queue.isEmpty { stop() } else { loadCurrent(autoplay: state == .playing) }
        }
        persistQueue()
    }

    /// A track removed while shuffled leaves the order shuffle returns to as well; it came
    /// back when shuffle was turned off. Call before removing from `queue`.
    private func forgetRemovedWhileShuffled(_ offsets: IndexSet) {
        guard var original = orderBeforeShuffle else { return }
        let removed = offsets.filter { queue.indices.contains($0) }
        if shuffleOriginIsValid, let origin = shuffleOrigin {
            let gone = Set(removed.map { origin[$0] })
            let kept = queue.indices.filter { !offsets.contains($0) }.map { origin[$0] }
            orderBeforeShuffle = original.indices.filter { !gone.contains($0) }.map { original[$0] }
            shuffleOrigin = kept.map { index in index - gone.filter { $0 < index }.count }
        } else {
            for song in removed.map({ queue[$0] }) {
                if let at = original.firstIndex(where: { $0.id == song.id }) { original.remove(at: at) }
            }
            orderBeforeShuffle = original
        }
    }

    /// Give the queued tracks with these ids another picture (a book's cover changed),
    /// and show it on Now Playing at once when one of them is playing. The order shuffle returns
    /// to gets it too: its songs are copies, and the old picture's file is gone by now.
    public func setArtwork(_ url: URL?, forSongIDs ids: Set<String>) {
        func repainted(_ songs: [NavidromeSong]) -> [NavidromeSong] {
            songs.map { song in
                guard ids.contains(song.id), song.artworkURL != url else { return song }
                var changed = song
                changed.artworkURL = url
                return changed
            }
        }
        guard !ids.isEmpty else { return }
        let stale = queue.contains { ids.contains($0.id) && $0.artworkURL != url }
            || (orderBeforeShuffle?.contains { ids.contains($0.id) && $0.artworkURL != url } ?? false)
        guard stale else { return }
        // The restore order first: setting `queue` keeps `orderBeforeShuffle` and its per-slot
        // origin as they are, so neither can be thrown away by the change.
        if let original = orderBeforeShuffle { orderBeforeShuffle = repainted(original) }
        queue = repainted(queue)
        persistQueue()
        pushNowPlaying()
    }

    /// Takes songs out of the queue by id, wherever they sit — including the one playing.
    ///
    /// For content that has been **deleted**, not merely skipped. Deleting a clipping unlinked
    /// its file and told the player nothing, and on Darwin an open file outlives its directory
    /// entry: the audio played happily to the end of something that no longer existed, and the
    /// queue went on offering it until someone pressed play and got a failure instead.
    ///
    /// One method rather than the same three lines at four delete sites — the phone's menu, the
    /// phone's list, the Mac's list, and the sync reconcile, which is the one nobody would think
    /// to write because it happens with nobody touching the machine.
    ///
    /// Delegates to `removeFromQueue(at:)`, which already advances to the successor when the
    /// current row goes, stops when the queue empties, and counts positions rather than
    /// searching by id — a queue can legitimately hold the same song twice.
    public func dropFromQueue(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let offsets = IndexSet(queue.indices.filter { ids.contains(queue[$0].id) })
        guard !offsets.isEmpty else { return }
        removeFromQueue(at: offsets)
    }

    /// Goes to the previous track (or restarts the current one at the start).
    ///
    /// - Parameter force: skip the restart-first rule and always step back a track.
    ///
    /// The 3-second rule is right for a human at a button, where the gap between hearing
    /// something and pressing is well under a second. It is wrong for a caller reaching
    /// through the control socket, where a round-trip takes seconds by construction — so
    /// `music_previous` would restart the current track almost every time and stepping back
    /// was effectively unreachable. Rather than tune a threshold that is correct for hands,
    /// the remote caller says which behaviour it means.
    public func previous(force: Bool = false) {
        cancelCrossfade()
        guard !queue.isEmpty else { return }
        bumpStateGeneration()
        let wasPlaying = state == .playing || state == .loading   // a pending retry meant to play (C1-23)
        if Self.previousRestartsCurrent(currentTime: currentTime, currentIndex: currentIndex, force: force) {
            seek(to: 0)
        } else {
            currentIndex -= 1
            loadCurrent(autoplay: wasPlaying)
            persistQueue()
        }
    }

    /// Whether `previous()` should restart the current track rather than step back.
    /// Pure, so the rule is testable without a player. Index 0 always restarts — there is
    /// nothing before it — and `force` cannot invent a track that doesn't exist.
    public nonisolated static func previousRestartsCurrent(
        currentTime: TimeInterval, currentIndex: Int, force: Bool
    ) -> Bool {
        if currentIndex == 0 { return true }
        return force ? false : currentTime > 3
    }

    public func seek(to seconds: TimeInterval) { seek(to: seconds, freshIntent: true) }

    /// - Parameter freshIntent: false when the seek restores a place parked in `pendingSeek` (a
    ///   restore, a retry, a reload of a stream that cannot start part-way in). That is the same
    ///   intent continuing, not a new one, and must not refill the early-end budget: a file
    ///   shorter than its metadata ended early, was reloaded at the playhead, sought there, ended
    ///   again, and with the budget refilled by each seek, looped for good.
    private func seek(to seconds: TimeInterval, freshIntent: Bool) {
        cancelCrossfade()
        bumpStateGeneration()
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        // Guard the clock while the deck's seek is in flight — it ticks every 0.25 s and
        // would otherwise clobber `currentTime` back to the *old* playhead before the seek
        // lands, snapping the scrubber back to where it was. The generation stamp means only
        // the latest seek's completion lifts the guard, so a fast drag (many seeks) doesn't
        // clear it early.
        seekGeneration &+= 1
        isSeeking = true
        currentTime = target
        // Each seek is a fresh intent, not a retry of the last one, so it gets a fresh recovery
        // budget. Measured live: three consecutive seeks into a long set each correctly refused a
        // spurious end, which exhausted a per-track budget of 3 — and the fourth seek skipped the
        // track. The bound exists to stop a genuinely broken stream looping forever, and that
        // still holds: nothing but a new user seek resets it.
        if freshIntent { spuriousEndRecoveries = 0 }
        // Moving the playhead off the end re-arms end handling.
        if !TrackBoundary.isAtEnd(currentTime: target, duration: duration) { didHandleEnd = false }
        pushNowPlaying()

        // Each deck runs its own seek decision, because they are genuinely different
        // questions: the engine repositions inside its spool or re-requests with
        // `timeOffset`, while AVPlayer asks the item what byte ranges it can reach and asks
        // us to re-request when it can't. Both reuse the same `StreamSeek` rules, and both
        // leave `isSeeking` up until their clock actually arrives at the target.
        activeDeck.seek(to: target)
    }

    /// Re-request the current track's stream starting at `offset`, preserving playback state.
    /// The way to reach a position in a stream that can't be byte-range seeked.
    private func reloadStream(startingAt offset: TimeInterval) {
        let wasPlaying = state == .playing
        isSeeking = false
        state = .loading
        isBuffering = true
        loadCurrent(autoplay: wasPlaying, startingAt: offset, isContinuation: true)
    }

    /// Sets the player volume from a 0–100 percentage. A positive volume unmutes.
    /// A user volume change counts as transport intervention (§4.2): it bumps the generation
    /// so an in-flight audio-focus duck/pause won't auto-restore over the user's new level.
    public func setVolume(percent: Int) {
        bumpStateGeneration()
        volumeGeneration &+= 1
        // The person took the level: a gentle alarm's rise stops and their level stands.
        cancelWakeRamp()
        // A duck ramp in flight is now stale: the user has taken the level themselves, and the
        // generation bump above has already cancelled any auto-restore. Leaving the ramp
        // running would drag their new level around for the rest of its duration — the slider
        // would move and then keep sliding on its own.
        duckRampTask?.cancel()
        duckRampTask = nil
        duckEnvelope = 1
        let target = max(0, min(percent, 100))
        // Clear the mute *before* assigning the level, not after. `volumePercent`'s didSet
        // calls `applyVolume()`, which reads `isMuted` — so the old order pushed the stale
        // "still muted" down to the deck and then never corrected it. Moving the slider to
        // unmute left an engine-owned track silent.
        if target > 0, isMuted { isMuted = false }
        volumePercent = target
    }

    /// Toggles mute independently of the volume level (the slider keeps its value).
    ///
    /// `applyVolume()` is the only path that reaches a deck — `isMuted` is a plain stored
    /// property with no `didSet` — so without this call, mute did nothing audible on an
    /// engine-owned track until some unrelated volume event happened to run. Four UI sites
    /// reach this: the menu-bar extra, the now-playing bar, the mini player and the Playback
    /// menu, and all four looked dead with the developer toggle on.
    public func toggleMute() {
        cancelWakeRamp()
        isMuted.toggle()
        applyVolume()
    }

    /// Push the user's level, mute, and the host's fade envelope to every deck.
    ///
    /// The envelope is the sleep-timer fade times the audio-focus duck — the two reasons the
    /// *host* has to be quieter. Each deck multiplies its own transport ramp on top and
    /// applies the loaded track's loudness normalization itself, which is what removed the
    /// second copy of both from this file. It also fixed a real disagreement: the host
    /// computed normalization from `nowPlaying`, which during a skip blend is already the
    /// *incoming* track, so the outgoing player briefly carried the wrong track's gain.
    public func applyVolume() {
        let envelope = fadeMultiplier * duckEnvelope * wakeEnvelope
        eachDeck {
            $0.applyLevel(volumePercent: volumePercent, isMuted: isMuted, envelope: envelope)
            $0.applyLoudness(mode: loudnessMode, preampDB: loudnessPreampDB)
        }
    }

    // Loudness-normalization math (loudnessHeadroom + loudnessMultiplier + normalizationGain) lives
    // in StreamingPlaybackController+Loudness.swift — pure ReplayGain functions, an internal task extraction.

    /// Ramp the fade envelope to `target` over `duration`, then run `then` (e.g. pause).
    /// Cancels any in-flight fade. Used for the sleep-timer fade-out.
    public func fade(to target: Float, duration: Double, then: (@MainActor () -> Void)? = nil) {
        fadeTask?.cancel()
        let start = fadeMultiplier
        fadeTask = Task { @MainActor [weak self] in
            let steps = 20
            for i in 1 ... steps {
                if Task.isCancelled { return }
                self?.fadeMultiplier = Fade.multiplier(step: i, of: steps, start: start, target: target)
                self?.applyVolume()
                try? await Task.sleep(for: .seconds(duration / Double(steps)))
            }
            if Task.isCancelled { return }
            self?.fadeMultiplier = target
            self?.applyVolume()
            then?()
        }
    }

    /// Reset the fade envelope to full (called when playback (re)starts a track).
    public func resetFade() {
        fadeTask?.cancel()
        fadeTask = nil
        fadeMultiplier = 1
        applyVolume()
    }


    // Sleep-timer (fixed-time + end-of-track, with a fade-out) lives in
    // StreamingPlaybackController+SleepTimer.swift.

    // MARK: - Loading

    /// - Parameters:
    ///   - startingAt: fetch the stream from this many seconds in (Subsonic `timeOffset`) rather
    ///     than from the top. Used to reach a position AVPlayer can't seek to in a transcode the
    ///     server is still encoding — see `StreamSeek`.
    ///   - isContinuation: this load re-fetches the track the listener is *already* playing (a
    ///     seek that needed a new stream, an EQ toggle) rather than starting one. It must be
    ///     inaudible bookkeeping-wise: no second "track started", no reset of the scrobble state,
    ///     and no re-application of the saved resume offset — which would otherwise yank the
    ///     playhead back to the resume point immediately after the listener chose a position.
    private func loadCurrent(autoplay: Bool, isRetry: Bool = false,
                             startingAt: TimeInterval = 0, isContinuation: Bool = false) {
        #if DEBUG
        loadCurrentCountForTesting += 1
        #endif
        reloadOnResume = false
        if !isRetry { sameTrackRetries = 0 } // a genuine (non-retry) load starts a fresh track
        // A place parked by a retry belongs to that track; another track must not seek to it.
        if !isRetry, !isContinuation { pendingSeek = nil }
        // A gentle alarm's rise stopped by Pause or Stop held its level; what plays next plays at
        // the person's volume (a rise under way is left to itself).
        releaseHeldWakeLevel()
        continuationNote = nil
        // The last track of a book still being made: ask for what follows now, while it plays,
        // on whichever deck it plays.
        continueQueueIfNeeded()
        // A fresh item can end again — clear the end-handled guard.
        didHandleEnd = false
        // A retry of a track that has already started carries on that play: one start, one
        // scrobble, one listen. Its pending resume offset, if not yet applied, still stands.
        let continuesThisPlay = isContinuation || (isRetry && startNotifiedForCurrentItem)
        if !continuesThisPlay {
            scrobbledCurrent = false
            startNotifiedForCurrentItem = false // set true by notifyTrackStarted (autoplay path)
            spuriousEndRecoveries = 0 // a new track starts with a fresh recovery budget
            // Close out the outgoing track's listening record before the new one begins.
            rotateListenRecord(to: nowPlaying)
        } else if isContinuation {
            // The listener just chose where to be; a pending resume must not override it.
            pendingResumeOffset = nil
        }
        guard let song = nowPlaying else {
            state = .idle
            return
        }
        // Clamp: an offset at or past the end would fetch an empty stream that instantly "ends".
        let offset = max(0, min(startingAt, max(0, Double(song.duration ?? 0) - 1)))
        // The **base** annotated URL, with no offset rewritten into it. Both decks take the
        // offset as an argument and do their own thing with it — the engine skips decoded
        // frames, the AVPlayer deck re-requests the stream with Subsonic `timeOffset` — and
        // handing them one URL each is what lets the load below be a single call rather than
        // a branch that builds two.
        let url: URL
        do {
            url = try annotatedStreamURL(song.id)
        } catch {
            streamingLog.error("stream URL failed: \(error.localizedDescription, privacy: .public)")
            // The deck still holds the previous track; left alone it plays on under this
            // track's name. Silence it and show the error. A load meant to play then skips on,
            // as a dead stream does once retried; asking for the URL again would get the same
            // answer, so no retries here, and a paused load never starts playback.
            if engineOwnsPlayback {
                engineDeck?.stop()
                engineOwnsPlayback = false
            }
            avDeck.clear()
            currentTime = offset
            duration = Double(song.duration ?? 0)
            let message = (error as? NavidromeError)?.errorDescription ?? error.localizedDescription
            state = .error(message)
            if autoplay { handleLoadFailure(message, afterEngineLadder: true) }
            return
        }

        // A library id is opaque; a podcast id is its enclosure URL and a local id its file path,
        // which can carry a feed token or the user's name, so those stay private (C1-22).
        if MediaKind(id: song.id) == .libraryTrack {
            streamingLog.info("streaming song id \(song.id, privacy: .public)")
        } else {
            streamingLog.info("streaming \(String(describing: MediaKind(id: song.id)), privacy: .public) \(song.id, privacy: .private)")
        }

        if autoplay { admitPlayback() }

        // EXPERIMENT (feat/audio-engine): route library stream tracks to the engine deck.
        // Routability is decided BEFORE the deck is resolved, so a host using a lazy
        // provider never builds an audio engine (or, on the phone, activates the audio
        // session) merely to discover the track was a podcast.
        let deck: any PlaybackDeck
        if EngineDeckBridge.canPlay(songID: song.id, url: url), let engine = resolveEngineDeck() {
            engineOwnsPlayback = true
            // Say which deck took the track. With two engines behind one transport, "is it
            // even on the new path?" is the first question of every diagnosis, and inferring
            // it from side effects is how you end up measuring the wrong thing — see the
            // now-playing bars, which looked reactive for a day while reading zeros.
            streamingLog.info("engine deck owns playback (AVAudioEngine) for \(song.id, privacy: .public)")
            // Nothing may be left on the AVPlayer side — a stale item would play in
            // parallel, and an emptied queue is also what stands its clock down.
            avDeck.clear()
            deck = engine
        } else {
            if engineOwnsPlayback {
                // Leaving the engine path (podcast, local file, deck detached): silence the
                // deck before AVPlayer takes over, or both would play at once.
                engineDeck?.stop()
                engineOwnsPlayback = false
            }
            deck = avDeck
        }

        // The retry paths park the playhead in `pendingSeek`. The engine takes it up front
        // as its offset, so a retried track resumes in place rather than restarting; the
        // AVPlayer path applies it when the item reaches `readyToPlay`, because its offset
        // is a `timeOffset` re-request the server honours only for a transcode.
        var startAt = offset
        if engineOwnsPlayback, let pending = pendingSeek {
            pendingSeek = nil
            startAt = max(offset, pending)
        }
        // Only a server transcode honours `timeOffset` (`StreamSeek.honoursTimeOffset`). Asked
        // of anything else, a download or book chapter on this device, a podcast enclosure or a
        // stored file the server sends as it is, the AVPlayer deck plays from the top while
        // counting the playhead from `startAt`. A track restored at launch, reloaded for the EQ
        // or a deck change, or after a stall, then played from 0:00 with the clock that many
        // seconds ahead, ran on past its end without moving on, and saved inflated podcast
        // progress. Those open at their start and seek to the place
        // once ready, the way a retried track does.
        let honoursOffset = StreamSeek.honoursTimeOffset(url, for: song)
        var deckStart = startAt
        if !engineOwnsPlayback, !honoursOffset, startAt > 0 {
            pendingSeek = startAt
            deckStart = 0
        }

        deck.load(
            song: song, url: url, startingAt: deckStart, autoplay: autoplay,
            headers: NavidromeConfig.customHeaders(for: url),
            supportsTimeOffset: honoursOffset
        )
        #if DEBUG
        lastStreamURLForTesting = avDeck.lastLoadedURL
        #endif
        currentTime = startAt
        // Seed duration from the track's metadata immediately — Navidrome transcodes on the
        // fly, so a deck often can't determine the stream's duration, which left the scrubber
        // stuck at 0:00. Each deck refines it through `onDuration` if it ever can.
        duration = Double(song.duration ?? 0)
        if autoplay {
            resetFade() // also pushes the level, now that the deck knows its track
            state = .playing
            if !continuesThisPlay { notifyTrackStarted(song) }
        } else {
            applyVolume()
            state = .paused
        }
        pushNowPlaying()

        // Continuous radio: top up the queue ahead of time so the last track never ends
        // on a hard stop (see autoplayEnabled / extendQueueIfNeeded).
        extendQueueIfNeeded()

        // True-gapless: buffer the next track so the OS advances with no gap. A no-op while
        // the engine owns playback — deck-mode transitions are hard cuts.
        preloadGaplessNextIfNeeded()
    }

    /// User-initiated retry of the current track after an error (the now-playing bar's **Retry**).
    /// Reuses the same-track reload path — preserving the playhead — and clears the automatic backoff
    /// counters so a manual retry always attempts, even after auto-retries were exhausted.
    public func retryCurrent() {
        guard nowPlaying != nil else { return }
        sameTrackRetries = 0
        consecutiveFailures = 0
        let resumeAt = currentTime
        if resumeAt > 1 { pendingSeek = resumeAt }
        state = .loading
        loadCurrent(autoplay: true, isRetry: true)
    }

    /// A stream item failed to load (bad format, auth, network). Surfaces the error
    /// and — so one dud track doesn't stall the whole queue — auto-skips to the next
    /// after a short beat, unless every track has failed (guarded to avoid a loop).
    ///
    /// `afterEngineLadder` marks a failure the engine deck has *already* laddered — it retries
    /// the same track at the playhead three times with backoff before it will report `.error`
    /// at all. Repeating that here made the two ladders multiply: each host retry reloaded the
    /// deck, which re-armed the engine's ladder underneath it, so one dead track cost about
    /// sixteen fetch cycles and half a minute of dead air before the queue moved on. Deck mode
    /// gets one owner for retries — the engine — and the host contributes the part the engine
    /// cannot: the skip. (§2.6; the AVPlayer path below is untouched, since nothing has
    /// retried for it.)
    private func handleLoadFailure(_ message: String, afterEngineLadder: Bool = false) {
        guard !outputRelinquished else { return }
        let generation = stateGeneration
        isBuffering = false
        // The deck's own stall watchdog is disarmed by this too: it re-checks the host's
        // intent before firing, and every branch below leaves `state` off `.playing`.
        // First, retry the SAME track with a capped backoff, preserving the playhead — a brief
        // outage (Wi-Fi blip, server restart) then recovers in place instead of skipping the
        // track and cascade-skipping the rest of the queue.
        if !afterEngineLadder, sameTrackRetries < Self.maxSameTrackRetries {
            sameTrackRetries += 1
            let resumeAt = currentTime
            let attempt = sameTrackRetries
            state = .loading
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Double(attempt) * 1.0)) // 1s, 2s, 3s
                guard let self, !outputRelinquished, generation == stateGeneration, case .loading = self.state else { return }
                if resumeAt > 1 { self.pendingSeek = resumeAt }
                self.loadCurrent(autoplay: true, isRetry: true)
            }
            return
        }
        // Exhausted same-track retries — treat it as a genuinely bad track and move on, with
        // the existing guard so an all-unplayable queue can't loop forever.
        sameTrackRetries = 0
        state = .error(message)
        consecutiveFailures += 1
        guard queue.count > 1, consecutiveFailures < queue.count else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !outputRelinquished, generation == stateGeneration, case .error = state else { return }
            switch Self.onManualNext(current: currentIndex, count: queue.count, repeatMode: repeatMode) {
            case let .play(idx):
                currentIndex = idx
                loadCurrent(autoplay: true)
                persistQueue()
            case .replay, .stop:
                break
            }
        }
    }

    #if DEBUG
    /// Test seam: drives the end-of-track handler without a real AVPlayer clock.
    public func simulateTrackEndedForTesting() { handleEnded() }
    /// Test seam: drives the load-failure handler without a real stream failure.
    public func simulateLoadFailureForTesting(_ message: String = "test failure",
                                              afterEngineLadder: Bool = false) {
        handleLoadFailure(message, afterEngineLadder: afterEngineLadder)
    }
    public var sameTrackRetriesForTesting: Int { sameTrackRetries }
    /// Test seam: the URL actually handed to `AVPlayerItem`, after provenance annotation and the
    /// `StreamSeek` rewrite — the only place the offset/transcode decisions become observable.
    public private(set) var lastStreamURLForTesting: URL?
    public var streamStartOffsetForTesting: TimeInterval { avDeck.streamStartOffset }
    /// Test seam: put the playhead at the end of the item, so a simulated end counts as genuine
    /// once the item's real length is known (`StreamSeek.isGenuineEnd`).
    public func placePlayheadAtEndForTesting() { currentTime = duration }
    /// Test seam: stand in for "this stream was fetched with `timeOffset`", which a local file
    /// can't produce (it is fully seekable, so a seek never needs a re-request).
    public func setStreamStartOffsetForTesting(_ seconds: TimeInterval) {
        avDeck.setStreamStartOffsetForTesting(seconds)
    }
    /// Test seam: force a queue snapshot without waiting for a transport event.
    public func persistQueueForTesting() { persistQueue() }
    /// Test seam: advance the listening accumulator without waiting out real playback.
    public func accumulateListeningForTesting(_ seconds: TimeInterval) { listenedSeconds += seconds }
    #endif

    /// A track finished. Hard-cut to the next queued track, or stop cleanly at the
    /// end of the queue (REQ-10 — stopped, not errored).
    private func handleEnded() {
        // Idempotent per item-end: both the AVPlayerItemDidPlayToEndTime notification and
        // the periodic-observer fallback can fire for the same end — only act once. Cleared
        // when a new item loads or the playhead seeks off the end.
        guard !didHandleEnd else { return }

        // Is this actually the end? A transcode the server is still encoding reports EOF when a
        // seek runs past what it has, and that is indistinguishable here from the track
        // finishing — which is how clicking the playbar 40 minutes into a long set used to skip
        // to the next track. The playhead settles it: a real end happens at the end. Anything
        // else means the stream ran out early, so re-request it from where the listener actually
        // is instead of abandoning the track. (See `StreamSeek`.)
        if !StreamSeek.isGenuineEnd(currentTime: currentTime, duration: duration),
           spuriousEndRecoveries < Self.maxSpuriousEndRecoveries {
            spuriousEndRecoveries += 1
            streamingLog.info(
                "ignoring end-of-stream at \(Int(self.currentTime))s of \(Int(self.duration))s, re-requesting")
            reloadStream(startingAt: currentTime)
            return
        }
        didHandleEnd = true

        // Final progress update so a finished episode is marked played (and its download can be
        // reaped). Reports the full duration as the position — that's what "reached the end" is.
        if let song = nowPlaying, duration > 1 {
            onProgressUpdate?(song, duration, duration)
        }

        // True-gapless: the `AVQueuePlayer` auto-advances the *audio* to the preloaded next
        // item with no gap. Rather than reload (which would re-buffer and insert a pause),
        // reconcile our logical state onto that already-queued item. We trust the preload's
        // presence rather than comparing against the deck's current item: the end
        // notification can fire before that flips, and the queue player is guaranteed to
        // advance to the item we inserted next.
        // Only when the preload still describes the track sitting at that index. If the queue
        // moved under it, the audio the OS is about to play is not the track we would name,
        // and reloading (a gap) is the honest outcome — a seamless boundary onto the wrong
        // song is worse than an audible one onto the right song.
        // A preload is never the item already playing: an end that finds one for the current
        // index is the end of a stale look-ahead, and advancing onto it replays the item.
        if isGaplessMode, let preload = avDeck.preload, preload.index != currentIndex,
           queue.indices.contains(preload.index), queue[preload.index].id == preload.songID {
            gaplessAdvanced(to: preload.index)
            return
        }
        if let stale = avDeck.preload {
            streamingLog.info("gapless preload stale at boundary (index \(stale.index, privacy: .public)), reloading instead")
            avDeck.clearPreparedNext()
        }
        advanceAfterEnd()
    }

    /// Decide what happens after the current track ends: honor an end-of-track sleep timer,
    /// else replay / advance / continue-radio / stop per the repeat + autoplay settings.
    /// Shared by the hard-cut end and the gapless end-of-queue (no preload) paths.
    private func advanceAfterEnd() {
        // Sleep timer armed to stop at the end of this track.
        if sleepAfterCurrentTrack {
            sleepAfterCurrentTrack = false
            // Spoken items stop *between* chapters (or episodes): the next one is loaded,
            // paused, so Play carries on with it rather than starting over the chapter that
            // was just heard to the end. Music keeps its old behaviour.
            if isSpokenNowPlaying, queue.indices.contains(currentIndex + 1) {
                currentIndex += 1
                loadCurrent(autoplay: false)
                persistQueue()
                return
            }
            state = .paused
            activeDeck.pause()
            currentTime = 0
            persistQueue()
            pushNowPlaying()
            return
        }
        switch Self.onTrackEnd(current: currentIndex, count: queue.count, repeatMode: repeatMode) {
        case .replay:
            loadCurrent(autoplay: true)
        case let .play(idx):
            currentIndex = idx
            loadCurrent(autoplay: true)
            persistQueue()
        case .stop:
            // The rest of a book still on its way: wait for it rather than stop.
            if waitForContinuation() { return }
            // Continuous radio: instead of stopping at the end, pull in similar tracks and
            // keep playing. Falls through to a real stop if autoplay is off or finds nothing.
            if autoplayEnabled, relatedProvider != nil, !queue.isEmpty {
                state = .loading
                pushNowPlaying()
                fetchRelated(playFirstNew: true)
            } else {
                endOfQueue()
            }
        }
    }

    // MARK: - Gapless queue

    /// The queue index the current track will advance to at its natural end, or nil when the
    /// track will replay or the queue will stop (nothing meaningful to preload).
    private func plannedNextIndex() -> Int? {
        guard case let .play(next) = Self.onTrackEnd(current: currentIndex, count: queue.count, repeatMode: repeatMode),
              next != currentIndex, queue.indices.contains(next) else { return nil }
        return next
    }

    /// Keep the deck's look-ahead item in sync with the current mode + queue: in gapless
    /// mode, buffer the next track so the OS advances to it with no gap; otherwise (or when
    /// the planned next changed) discard any stale preload. Idempotent — safe to call after
    /// any queue mutation or setting change.
    ///
    /// *Which* track is next is queue policy and stays here; holding the item is AVPlayer
    /// mechanics and lives on `AVPlayerDeck`. It stays off `PlaybackDeck` on purpose: having
    /// no gapless path is a fact about the engine, not a gap in the protocol, and a
    /// no-op-on-one-deck method would make the two look interchangeable.
    private func preloadGaplessNextIfNeeded() {
        // Engine deck: the look-ahead is meaningless while it owns playback — deck-mode
        // transitions are hard cuts (documented degradation).
        guard !engineOwnsPlayback else { return }
        let planned = plannedNextIndex()
        // Reap in-flight prefetches for tracks that are no longer the planned next (e.g. after
        // rapid skipping), so stale full-file downloads don't pile up competing with the live
        // stream on the same link.
        let plannedID = planned.map { queue[$0].id }
        gaplessPrefetcher.reap(keeping: plannedID)
        // Drop a preload that no longer matches (mode off, queue reordered, crossfade on…).
        // Matched on song *and* index: comparing index alone let a removal shift a different
        // track into the preloaded slot and keep the stale item queued.
        if let existing = avDeck.preload, !isGaplessMode || !existing.matches(index: planned, songID: plannedID) {
            avDeck.clearPreparedNext()
        }
        guard isGaplessMode, state == .playing, !isCrossfading, !sleepAfterCurrentTrack,
              avDeck.preload == nil, let planned else { return }
        let songID = queue[planned].id
        // Marked as a prefetch: this downloads a whole track that may never be heard, and an
        // unmarked one is counted as a complete play by anything reading the server's access log.
        guard let annotated = try? annotatedStreamURL(songID) else { return }
        // `prefetch=1` is a note for our server's log, and not something to send a podcast host.
        let streamURL = MediaKind(id: songID) == .libraryTrack ? Self.markPrefetch(annotated) : annotated
        // Prefer an already-prefetched local file (or an offline download, which
        // streamURLProvider already resolves to a file URL) so the handoff is gap-free.
        let preloadURL = GaplessPreload.preloadURL(stream: streamURL, cached: gaplessPrefetcher.cachedURL(for: songID))
        guard avDeck.prepareNext(song: queue[planned], at: planned, url: preloadURL) else { return }
        streamingLog.info("gapless preloaded next → queue index \(planned, privacy: .public)\(preloadURL.isFileURL ? " (local)" : " (stream)")")
        // If the next track is a network stream, prefetch it to disk so we can swap the
        // queued item to a local file before the boundary — zero-gap even on transcoded
        // streams that AVFoundation won't pre-buffer as a queued item.
        if !preloadURL.isFileURL {
            startGaplessPrefetch(songID: songID, streamURL: streamURL, index: planned)
        }
    }

    /// A song in the queue has other audio under it: a book chapter or a reading made again in
    /// another voice, or put back in its old one (`ClippingStore.replaceAudio`).
    ///
    /// The file is replaced under the same name, but an `AVPlayerItem` already made from it
    /// keeps the old audio, since an open file outlives its name. The player held two: the
    /// track it is on (playing, paused or stopped), and the gapless next track, queued as soon
    /// as the current one starts. Both played the old voice, the next chapter in full, and only
    /// a relaunch, which builds every item afresh, brought the new one. So:
    /// - the queue takes the song as it is now (its length, and its URL when the new audio is
    ///   another kind of file);
    /// - a gapless or crossfade item made from the old audio is dropped, and the next one is
    ///   made from the new file;
    /// - the current track is opened again at the same place, as a share of its length, since
    ///   another voice reads at another pace; playing goes on playing, paused stays paused, and
    ///   stopped stays stopped at its start.
    func audioReplaced(_ replacement: ClippingStore.AudioReplacement, clippings: ClippingStore? = nil) {
        let old = replacement.previousSongID
        let song = replacement.song
        guard queue.contains(where: { $0.id == old }) else { return }
        let wasCurrent = nowPlaying?.id == old
        // A replacement can arrive before the first ready/clock callback. Carry the parked
        // seek or saved resume into its new duration instead of persisting the interim zero.
        let place = pendingSeek ?? pendingResumeOffset ?? currentTime
        // A blend into or out of it is made of the old audio: end it, and the boundary that
        // follows is an ordinary one, made from the new file. A blend between other tracks
        // carries on.
        if isCrossfading || avDeck.isCrossfadeRampActive, wasCurrent || avDeck.crossfadeSongID == old {
            cancelCrossfade()
        }
        if let preload = avDeck.preload, preload.songID == old { avDeck.clearPreparedNext() }
        queue = queue.map { $0.id == old ? song : $0 }
        orderBeforeShuffle = orderBeforeShuffle?.map { $0.id == old ? song : $0 }
        if queueSourceSongIDs?.remove(old) != nil { queueSourceSongIDs?.insert(song.id) }
        defer { persistQueue() }   // the queue as it is now, and the place in the new audio
        streamingLog.info("audio replaced under the queue for \(song.title, privacy: .public)\(wasCurrent ? " (current track)" : "")")
        guard wasCurrent, !engineOwnsPlayback else {
            preloadGaplessNextIfNeeded()
            return
        }
        // A file on this device has no server to honour a stream offset: it opens at its start
        // and seeks to the place once ready, a reading as well as a chapter.
        let newLength = song.duration.map(Double.init)
        let target = min(Self.samePlace(place, from: replacement.previousDurationSeconds, to: newLength),
                         max(0, (newLength ?? .infinity) - 1))
        switch state {
        case .playing, .loading, .paused:
            pendingSeek = target > 0 ? target : nil
            loadCurrent(autoplay: state != .paused, isContinuation: true)
            if target > 0 { currentTime = target }
            // A paused item may emit no further clock after the seek. Keep its book's saved
            // place aligned now, so main Resume cannot replace it with the interim zero.
            lastProgressSaveTime = target
            if let clippings {
                BookPlayback.preservePlaceAfterAudioReplacement(song, time: target, clippings: clippings)
            }
        case .idle:
            // Stopped keeps its track at 0:00 for a later Play; that track is now the new file.
            guard avDeck.hasCurrentItem else { return }
            loadCurrent(autoplay: false, isContinuation: true)
            state = .idle
            pushNowPlaying()
        case .error:
            break   // Retry opens the file again, and finds the new audio.
        }
    }

    /// The same place in audio of another length: the same share of it. Unchanged when either
    /// length is unknown.
    nonisolated static func samePlace(_ seconds: TimeInterval, from oldLength: Double?, to newLength: Double?) -> TimeInterval {
        guard let oldLength, let newLength, oldLength > 0, newLength > 0 else { return seconds }
        return seconds * newLength / oldLength
    }

    /// Withdraw a gapless preload that was already set up before "pause at end of track"
    /// got armed. `avDeck` is `private` to this file, so `+SleepTimer` (a different file in
    /// this module) reaches it through here.
    ///
    /// True gapless has the `AVQueuePlayer` hand off to the next track's *audio* on its own,
    /// before `handleEnded()` ever runs — so a preload set up while gapless was already
    /// playing (e.g. by `play()`, before the sleep timer was armed) survives
    /// `preloadGaplessNextIfNeeded()`'s own `!sleepAfterCurrentTrack` guard, which only
    /// stops a *new* preload from being made and does nothing about one already sitting in
    /// the queue. Without this, arming "pause at end of track" while gapless had already
    /// queued the next item did not pause: `handleEnded()` found the preload, reconciled
    /// onto it, and kept playing straight through the boundary the sleep timer was meant to
    /// stop at.
    func withdrawGaplessPreloadForSleepTimer() {
        avDeck.clearPreparedNext()
    }

    /// Download the queued next stream to the prefetch cache; when it lands (and it's still
    /// the queued gapless next), swap the streaming item for the local file so the boundary
    /// is a gap-free local handoff.
    private func startGaplessPrefetch(songID: String, streamURL: URL, index: Int) {
        guard !gaplessPrefetcher.isPrefetching(songID) else { return }
        // Respect the user's "Wi-Fi only" preference on metered connections — the streamed
        // handoff still works, it just isn't pre-cached (a small buffer at the seam).
        if !GaplessPreload.shouldPrefetch(wifiOnly: gaplessPrefetchWifiOnly, metered: networkIsMetered()) {
            streamingLog.info("gapless prefetch skipped: metered connection (Wi-Fi only)")
            return
        }
        gaplessPrefetcher.prefetch(songID: songID, from: streamURL, index: index) { [weak self] songID, index, local in
            self?.adoptPrefetchedNext(songID: songID, index: index, localURL: local)
        }
    }

    /// Swap the queued (streaming) gapless-next item for its freshly prefetched local file —
    /// but only if it's still the queued next and we haven't already advanced onto it.
    private func adoptPrefetchedNext(songID: String, index: Int, localURL: URL) {
        // The download that finishes is the one that was started, but the queue may have
        // moved on while it ran — hence checking the queue's song at that index here, and
        // the preload's own identity (plus that we have not already advanced onto it) in the
        // deck, which is the only place that can see the item.
        guard isGaplessMode, queue.indices.contains(index), queue[index].id == songID,
              avDeck.swapPreparedNext(to: localURL, index: index, songID: songID) else { return }
        #if DEBUG
        gaplessLocalSwapCountForTesting += 1
        #endif
        streamingLog.info("gapless preload swapped to local prefetch → zero-gap (index \(index, privacy: .public))")
    }

    /// Cancels any in-flight gapless prefetch downloads (queue cleared / stopped).
    private func cancelGaplessPrefetch() {
        gaplessPrefetcher.cancelAll()
    }

    /// Current size of the gapless prefetch cache on disk, in bytes.
    public var gaplessCacheSizeBytes: Int64 { gaplessPrefetcher.cacheSizeBytes }

    /// A local file for `songID` if the gapless prefetcher has already pulled one down.
    ///
    /// Exposed so the scrubber can draw a real waveform for a *streamed* track. The
    /// waveform has been downloads-only since it shipped — reasonably, since a live stream
    /// cannot be analysed — but the prefetcher has been quietly writing the next track to
    /// disk all along for gapless playback. By the time you are listening to it, the file
    /// is right there.
    public func prefetchedLocalURL(for songID: String) -> URL? {
        gaplessPrefetcher.cachedURL(for: songID)
    }

    /// Empties the gapless prefetch cache. Safe during playback: cancels in-flight
    /// prefetches and drops any queued preload that may point at a file we're deleting, then
    /// rebuilds it from the stream so the next boundary still has something to advance to.
    public func clearGaplessCache() {
        cancelGaplessPrefetch()
        avDeck.clearPreparedNext()
        gaplessPrefetcher.clearCache()
        preloadGaplessNextIfNeeded()
    }

    /// The OS gaplessly advanced to the preloaded next track — sync our logical state onto
    /// the item already playing (no reload, no re-buffer), then preload the one after it.
    private func gaplessAdvanced(to index: Int) {
        guard queue.indices.contains(index) else { return }
        let song = queue[index]
        // The deck adopts the item it is already playing: observers, offset and level. It
        // refuses if the preload has gone, and then there is nothing to reconcile onto.
        if state == .playing { admitPlayback() }
        guard avDeck.adoptPreparedNext() else { return }
        #if DEBUG
        gaplessAdvanceCountForTesting += 1
        #endif
        streamingLog.info("gapless advance → queue index \(index, privacy: .public) (no reload)")
        currentIndex = index
        pendingSeek = nil
        currentTime = 0
        duration = Double(song.duration ?? 0)
        didHandleEnd = false
        rotateListenRecord(to: song)
        scrobbledCurrent = false
        resetFade()
        state = .playing
        notifyTrackStarted(song)
        pushNowPlaying()
        persistQueue()
        extendQueueIfNeeded()
        continueQueueIfNeeded()
        preloadGaplessNextIfNeeded()
    }

    // MARK: - Continuing queue

    /// Ask for what follows the last track while it plays, so it is here (downloaded, or made)
    /// before the boundary rather than after it. Only when the current track is the last, the
    /// queue is not repeating, and the source says more follows it.
    private func continueQueueIfNeeded() {
        guard let source = continuationSource, repeatMode == .off, let seed = nowPlaying,
              currentIndex == queue.count - 1, continuationFetch?.seedID != seed.id,
              continuationEnd?.seedID != seed.id, source.continues(after: seed) else { return }
        startContinuation(after: seed, source: source)
    }

    private func startContinuation(after seed: NavidromeSong, source: any QueueContinuationSource) {
        continuationFetch?.task.cancel()
        let task = Task { [weak self] in
            let result = await source.continuation(after: seed)
            guard !Task.isCancelled else { return }
            self?.finishContinuation(after: seed, result)
        }
        continuationFetch = (seed.id, task)
    }

    private func cancelContinuation() {
        continuationFetch?.task.cancel()
        continuationFetch = nil
        continuationEnd = nil
        continuationWait = nil
        continuationNote = nil
    }

    /// The end of the queue with more of it on the way: wait for it, saying so, rather than
    /// stop. Returns false when nothing follows, for the ordinary end. A continuation that has
    /// already said nothing more comes stops here, with its reason.
    private func waitForContinuation() -> Bool {
        guard let source = continuationSource, repeatMode == .off, let seed = nowPlaying else { return false }
        if let end = continuationEnd, end.seedID == seed.id {
            continuationEnd = nil
            if let reason = end.reason {
                continuationNote = reason
                postToast(reason, symbol: "exclamationmark.triangle", seconds: 6)
            }
            return false
        }
        guard continuationFetch?.seedID == seed.id || source.continues(after: seed) else { return false }
        streamingLog.notice("end of queue at index \(self.currentIndex, privacy: .public): waiting for what follows")
        continuationWait = stateGeneration
        currentTime = duration
        state = .loading
        activeDeck.pause()
        if let text = source.waitingText(after: seed) {
            continuationNote = text
            postToast(text, symbol: "hourglass", seconds: 4)
        }
        pushNowPlaying()
        if continuationFetch?.seedID != seed.id { startContinuation(after: seed, source: source) }
        return true
    }

    /// What follows has come, or will not. Appended only onto the queue it was asked for (its
    /// track still the last), and played at once only when the end was waiting for it with no
    /// transport action since.
    private func finishContinuation(after seed: NavidromeSong, _ result: QueueContinuation) {
        guard continuationFetch?.seedID == seed.id else { return }
        continuationFetch = nil
        let waitedFrom = continuationWait
        continuationWait = nil
        guard queue.last?.id == seed.id else { return }
        // Still on the track it follows, at the end of it: waiting, or paused while waiting.
        let onSeed = currentIndex == queue.count - 1
        let stillWaiting = waitedFrom != nil && onSeed
        let untouched = stillWaiting && waitedFrom == stateGeneration
        switch result {
        case let .more(songs):
            let existing = Set(queue.map(\.id))
            let fresh = songs.filter { !existing.contains($0.id) }
            guard !fresh.isEmpty else {
                if stillWaiting {
                    continuationNote = nil
                    endOfQueue()
                }
                return
            }
            let firstNew = queue.count
            queue.append(contentsOf: fresh)
            // The book's own later chapters, arriving as they are made: still the
            // book, so the book's Pause and Resume keep recognising it. Radio and
            // autoplay top-ups go the other way and do not join.
            queueSourceSongIDs?.formUnion(fresh.map(\.id))
            noteAppendedWhileShuffled(fresh)
            persistQueue()
            streamingLog.notice("continuation: \(fresh.count, privacy: .public) joined the queue at index \(firstNew, privacy: .public)\(untouched ? ", playing now" : "", privacy: .public)")
            if untouched {
                currentIndex = firstNew
                loadCurrent(autoplay: true)
            } else if stillWaiting || (onSeed && state != .playing
                                       && TrackBoundary.isAtEnd(currentTime: currentTime, duration: duration)) {
                // Paused while waiting, or stopped at the end of the last track: the new chapter
                // is ready for Play, which would otherwise start the one just heard over again.
                currentIndex = firstNew
                loadCurrent(autoplay: false)
            } else {
                preloadGaplessNextIfNeeded()
            }
        case let .ended(reason):
            streamingLog.notice("continuation ended after index \(self.queue.count - 1, privacy: .public)\(reason == nil ? "" : " with a reason", privacy: .public)")
            if stillWaiting {
                continuationNote = reason
                if let reason { postToast(reason, symbol: "exclamationmark.triangle", seconds: 6) }
                endOfQueue()
            } else {
                continuationEnd = (seed.id, reason)
            }
        }
    }

    #if DEBUG
    /// Test seam: whether a request for what follows the last track is in flight.
    public var isContinuingForTesting: Bool { continuationFetch != nil }
    #endif

    /// The genuine end-of-queue stop (autoplay off, or it had nothing more to add).
    /// Internal rather than private so a test can play the queue out without audio.
    func endOfQueue() {
        currentTime = duration
        state = .idle
        activeDeck.pause()
        persistQueue()
        pushNowPlaying()
        onStop?()
    }

    /// Prefetch: when the queue is nearly exhausted, append tracks similar to the current
    /// one so playback never hits a hard stop. No-op unless autoplay is on, a provider is
    /// wired, we're within two tracks of the end, not repeating the list, and not already
    /// fetching. Called as tracks load so the top-up lands before the last one ends.
    private func extendQueueIfNeeded() {
        guard autoplayEnabled, relatedProvider != nil, repeatMode == .off,
              !queue.isEmpty, currentIndex >= queue.count - 2, !autoplayFetching else { return }
        fetchRelated(playFirstNew: false)
    }

    /// Fetch "more like the current track" and append (deduped against the queue). With
    /// `playFirstNew`, jump to the first appended track and play it — the end-of-queue
    /// continuation. If nothing comes back on that path, stop for real.
    private func fetchRelated(playFirstNew: Bool) {
        guard let seed = nowPlaying, let relatedProvider, !autoplayFetching else {
            if playFirstNew { endOfQueue() }
            return
        }
        autoplayFetching = true
        let generation = stateGeneration
        Task { [weak self] in
            let more = await relatedProvider(seed)
            guard let self else { return }
            self.autoplayFetching = false
            // Freshness: a user action may have happened while we were fetching.
            if playFirstNew {
                // The end-of-queue continuation must not yank playback if the user stopped or
                // started something else in the meantime.
                guard self.stateGeneration == generation, self.nowPlaying?.id == seed.id else { return }
            } else {
                // A background top-up is harmless to append, but not onto a queue the user
                // cleared or replaced — so require the seed to still be present.
                guard self.queue.contains(where: { $0.id == seed.id }) else { return }
            }
            let existing = Set(self.queue.map(\.id))
            let fresh = more.filter { !existing.contains($0.id) }
            guard !fresh.isEmpty else {
                if playFirstNew { self.endOfQueue() }
                return
            }
            let firstNew = self.queue.count
            self.queue.append(contentsOf: fresh)
            self.noteAppendedWhileShuffled(fresh)
            self.persistQueue()
            if playFirstNew {
                self.currentIndex = firstNew
                self.loadCurrent(autoplay: true)
            } else {
                // Radio top-up landed — the last track now has a gapless "next" to flow into.
                self.preloadGaplessNextIfNeeded()
            }
        }
    }

    // MARK: - Crossfade

    /// From the periodic clock tick: begin a crossfade into the next track when we're
    /// within the crossfade window of the end. No-op when crossfade is off (0s) — the
    /// classic hard-cut end handler runs instead.
    private func maybeStartCrossfade() {
        // A real crossfade window, or neither (classic hard cut / true-gapless handoff).
        // Gapless no longer blends here — the AVQueuePlayer auto-advances the audio itself.
        // Open the window EARLIER than the audible blend by roughly the time an incoming
        // stream takes to become audible. The ramp now waits for readiness before fading,
        // and waiting inside the window would eat it — the blend would finish late, or get
        // truncated by the outgoing track actually ending.
        let window = Crossfade.preRollWindow(
            window: crossfadeSeconds,
            expectedLatency: Crossfade.assumedStreamLatency,
            duration: duration
        )
        guard !engineOwnsPlayback, // deck-mode transitions are hard cuts (documented)
              state == .playing, !isCrossfading,
              Crossfade.inWindow(currentTime: currentTime, duration: duration, window: window) else { return }
        // Never crossfade a podcast (spoken word) — and crossfading suppresses the outgoing
        // track's end handler, which is a podcast's only played/auto-remove trigger.
        if nowPlaying?.isPodcastEpisode == true { return }
        guard case let .play(nextIndex) = Self.onTrackEnd(current: currentIndex, count: queue.count, repeatMode: repeatMode),
              nextIndex != currentIndex, queue.indices.contains(nextIndex) else { return }
        startCrossfade(to: nextIndex, duration: window)
    }

    /// Start the second player on `nextIndex` at silence and ramp the two volumes past
    /// each other over `crossfadeSeconds`, then promote it in `finishCrossfade`.
    private func startCrossfade(to nextIndex: Int, duration seconds: Double) {
        // Via `annotatedStreamURL`, not the raw provider: a crossfaded track otherwise streams
        // without the `playedFrom` annotation, so its play lands in the server log with no
        // provenance — and provenance is the only way to tell which playlist a play came from,
        // which is what every judgement about whether a playlist works is made from. It also
        // picks up the native-format passthrough (see `StreamSeek`).
        guard let url = try? annotatedStreamURL(queue[nextIndex].id) else { return }
        isCrossfading = true
        crossfadeTargetID = queue[nextIndex].id
        didHandleEnd = true // suppress the outgoing track's normal end handler
        // ...but still report the outgoing track as completed, so its final progress is saved
        // (played-state, download auto-remove) — the suppressed handler was their only trigger.
        // Harmless for music; correctness for any non-podcast that reports progress.
        if let outgoing = nowPlaying, duration > 0 { onProgressUpdate?(outgoing, duration, duration) }
        let targetIn = Float(volumePercent) / 100 * wakeEnvelope
            * Self.normalizationGain(for: queue[nextIndex], mode: loudnessMode, preampDB: loudnessPreampDB)
        // The deck owns the second player and the ramp loop; we decide when to blend, which
        // track to blend into, and what happens to the queue when it lands.
        admitPlayback()
        avDeck.beginCrossfade(into: queue[nextIndex], url: url, targetIn: targetIn,
                              duration: seconds, rate: effectiveRate(for: queue[nextIndex])) { [weak self] in
            self?.finishCrossfade(to: nextIndex)
        }
    }

    /// Promote the blended-in player and advance the queue — the "hard cut" that happens
    /// under the cover of the completed fade.
    /// - Parameter alreadyAdvanced: true when the caller advanced the queue *before* the fade
    ///   started (a manual skip). The transport must move the instant you press skip — deferring
    ///   it until the ramp completes would make `music_next` and the UI report the previous track
    ///   for the length of the blend. In that case this only swaps the players; the queue
    ///   bookkeeping and `notifyTrackStarted` already happened and must not fire twice.
    private func finishCrossfade(to aimedIndex: Int, alreadyAdvanced: Bool = false) {
        // The queue may have changed under the blend; land on the track actually blended in.
        var nextIndex = aimedIndex
        if !alreadyAdvanced, let target = crossfadeTargetID,
           !(queue.indices.contains(aimedIndex) && queue[aimedIndex].id == target) {
            nextIndex = crossfadeTargetIndex ?? -1
        }
        crossfadeTargetID = nil
        skipBlendTarget = nil
        // Bailing out must not leave the incoming player running. This returns when the
        // queue changed under the fade (an index that no longer exists) or when a transport
        // action already cleared the flag — and in both cases the blended-in player is still
        // playing. Stopping it here is the difference between a dropped transition and a
        // track nobody can turn off.
        guard isCrossfading, queue.indices.contains(nextIndex) else {
            if avDeck.isCrossfadeRampActive {
                isCrossfading = false
                avDeck.cancelCrossfade()
                applyVolume()
            }
            return
        }
        guard avDeck.promoteCrossfade() else {
            isCrossfading = false
            applyVolume()
            return
        }
        isCrossfading = false
        didHandleEnd = false
        // A crossfade is a track boundary like any other, so the outgoing track's listening
        // record closes here too. Unconditional: `alreadyAdvanced` only means the logical index
        // was reconciled elsewhere, not that the boundary didn't happen. (A manual skip is a
        // short crossfade, so this is the path most track changes actually take.)
        rotateListenRecord(to: queue[nextIndex])
        if !alreadyAdvanced {
            currentIndex = nextIndex
            pendingSeek = nil
            currentTime = 0
            duration = Double(queue[nextIndex].duration ?? 0)
            scrobbledCurrent = false
        }
        fadeMultiplier = 1
        applyVolume()
        state = .playing
        if !alreadyAdvanced {
            notifyTrackStarted(queue[nextIndex])
            pushNowPlaying()
            persistQueue()
        }
        extendQueueIfNeeded()
        continueQueueIfNeeded()
        // The promoted player starts with nothing queued behind it; buffer the new next so the
        // following boundary is gapless rather than a reload.
        preloadGaplessNextIfNeeded()
    }

    /// Abort an in-flight crossfade (a transport action interrupted it): stop the second
    /// player, restore the current player's volume, and let the action proceed normally.
    ///
    /// Guarded on the ramp's *actual* state as well as the flag. The flag here and the ramp
    /// on the deck can disagree — `finishCrossfade` used to bail out of its guard leaving a
    /// live second player behind — and once they did, this returned early and no transport
    /// action could ever stop that player again. The symptom is a track that keeps playing
    /// under everything you choose afterwards, two at once, with no way to silence it short
    /// of killing the app. The flag is a belief; the ramp is the truth.
    public func cancelCrossfade() {
        guard isCrossfading || avDeck.isCrossfadeRampActive else { return }
        // A skip blend has already moved the transport onto its target, so dropping the incoming
        // player would leave the *previous* track sounding under the current one's name, and the
        // action that interrupted the blend (a seek, a pause) would land on the wrong track. That
        // is what a seek straight after Next did on the iPhone: chapter 2 played on, labelled
        // chapter 3 with chapter 2's length. Complete the blend as a cut instead.
        if let target = skipBlendTarget, target == currentIndex, isCrossfading,
           avDeck.isCrossfadeRampActive, queue.indices.contains(target) {
            finishCrossfade(to: target, alreadyAdvanced: true)
            if !isCrossfading, !avDeck.isCrossfadeRampActive { return }
        }
        skipBlendTarget = nil
        crossfadeTargetID = nil
        isCrossfading = false
        avDeck.cancelCrossfade()
        didHandleEnd = false
        applyVolume()
    }

    // MARK: - Persistence

    /// Snapshot of the queue for cross-launch restore.
    private struct QueueSnapshot: Codable {
        var songs: [NavidromeSong]
        var index: Int
        var position: Double
        var source: QueueSource?
        /// Added for an internal task; absent from older snapshots, which decode it as nil.
        var sourceSongIDs: [String]?
        /// While shuffled, the order shuffle returns to and each slot's place in it. Absent from
        /// older snapshots and when not shuffled. Without them a queue restored shuffled could
        /// never be unshuffled (C1-18).
        var orderBeforeShuffle: [NavidromeSong]?
        var shuffleOrigin: [Int]?
    }

    /// The queue's storage, with the protections every other precious store has.
    ///
    /// It had none: a truncated blob decoded to nil, `restoreQueue` returned, and the first
    /// `persistQueue()` after launch — one of eighteen call sites — wrote the empty queue over
    /// it. A long set simply vanished, with nothing said and nothing kept (S-F14). Now the bad
    /// bytes are preserved under a sibling key, a `.bak` holds the last good snapshot, and a
    /// snapshot from a newer build is read rather than downgraded.
    ///
    /// Computed rather than stored because `defaults` is injected per instance and the tests
    /// build a controller per test; a stored one would be no cheaper and would have to be kept
    /// in step with it.
    private var queueStore: VersionedStore<QueueSnapshot> {
        VersionedStore<QueueSnapshot>(backing: .defaults(defaults, key: Self.queueKey),
                                      currentVersion: 1, keepBackup: true,
                                      log: Logger(subsystem: "io.tonebox.baton",
                                                  category: "PlayQueue"))
    }

    private func persistQueue() {
        let snapshot = QueueSnapshot(songs: queue, index: currentIndex, position: currentTime, source: queueSource,
                                     sourceSongIDs: queueSourceSongIDs.map { $0.sorted() },
                                     orderBeforeShuffle: isShuffled ? orderBeforeShuffle : nil,
                                     shuffleOrigin: isShuffled && shuffleOriginIsValid ? shuffleOrigin : nil)
        queueStore.save(snapshot)
    }

    /// Restores the persisted queue in a **paused** state at the saved position.
    /// Playback never auto-starts on launch. Safe to call once at startup.
    public func restoreQueue() {
        guard let snapshot = queueStore.load(), !snapshot.songs.isEmpty else { return }
        queue = snapshot.songs
        currentIndex = max(0, min(snapshot.index, snapshot.songs.count - 1))
        queueSource = snapshot.source
        queueSourceSongIDs = snapshot.sourceSongIDs.map(Set.init)
        if isShuffled, let original = snapshot.orderBeforeShuffle, original.count >= snapshot.songs.count {
            orderBeforeShuffle = original
            if let origin = snapshot.shuffleOrigin, origin.count == queue.count,
               origin.allSatisfy(original.indices.contains) {
                shuffleOrigin = origin
            }
        }
        // Ask the server for the stream *from* the saved position rather than loading at 0 and
        // seeking: a long set resumes instantly and correctly even on a cold transcode, which
        // can't be seeked at all (see `StreamSeek`).
        loadCurrent(autoplay: false, startingAt: max(0, snapshot.position))
    }

    /// A one-line "now playing" summary for the `music_now_playing` tool.
    public var nowPlayingSummary: String {
        guard let song = nowPlaying else { return "Nothing is playing." }
        let verb = switch state {
        case .playing: "Playing"
        case .paused: "Paused"
        case .loading: "Loading"
        case .idle: "Stopped"
        case .error: "Error"
        }
        return "\(verb): \(song.displayLine) [\(currentIndex + 1)/\(queue.count)]"
    }
}
