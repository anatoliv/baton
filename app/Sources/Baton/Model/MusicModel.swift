import AVFoundation
import Foundation
import Observation
import BatonSubsonicKit

/// The self-contained root for the music player — owns the playback engine, the library,
/// history, scrobblers, radio bans, and the equalizer, and wires them together. Grouped out
/// of `AppModel` so the player has a single root object: Tonebox embeds one via `AppModel`
/// (which forwards these members, so every existing `appModel.music` / `appModel.musicLibrary`
/// call-site is unchanged), and a future standalone build can instantiate `MusicModel`
/// directly. Behaviour is identical to the previous inline `AppModel` music members + wiring.
@MainActor
@Observable
final class MusicModel {
    /// Streams + plays music from the configured Navidrome server.
    let music: StreamingPlaybackController
    /// Full-player library: search/browse state + optimistic like/rating + playlist CRUD.
    let musicLibrary = MusicLibraryStore()
    /// Local listening history — Recently Played + top tracks/artists stats.
    let musicHistory = MusicPlayHistory()
    /// Albums and artists opened from Search, shared with the iPhone. Distinct from
    /// `FilterHistory`, which remembers the strings typed rather than what they found.
    let searchRecents = SearchRecents()
    /// Tracks excluded from radio/autoplay suggestions ("don't play in radio").
    let musicRadioBans = MusicRadioBans()
    /// External scrobbling to ListenBrainz (opt-in via a user token).
    let musicScrobbler = MusicScrobbler()
    /// External scrobbling to Last.fm (opt-in via API key/secret + browser auth).
    let musicLastFM = MusicLastFM()
    /// Owns all scrobble policy — server play-counts + "now playing", threshold-gated
    /// completed listens, podcast exclusion, the durable offline retry queue, and whether
    /// Last.fm/ListenBrainz are scrobbled by Baton or delegated to the server.
    let scrobbler: ScrobbleService
    /// 10-band equalizer for the music player (off by default).
    let musicEqualizer: MusicEqualizer
    /// Internet-radio stations + raw-stream player + lazily-resolved logos/genre.
    let internetRadio = InternetRadioStore()
    /// Fetches the other device's place before a book's Play: the preference sync
    /// scheduler's forced sync, set while that scheduler runs. Nil when sync is switched off
    /// (`BATON_DEBUG_PREFERENCE_SYNC=off`) or has not started, and then Play starts at once.
    @ObservationIgnored var bookPlacePull: (@MainActor () async -> Bool)?
    /// Cross-device handoff saver — pushes the queue to the server's play-queue slot
    /// on pause so another Baton (the iPhone) can continue mid-track.
    let queueHandoff: QueueHandoff
    /// Whether the active server implements the Subsonic podcast API (Navidrome does not).
    /// Selects which backend the Podcasts tab uses (server-side vs. client-side RSS).
    let podcastCapability = PodcastCapabilityStore()
    /// Client-side podcast subscriptions (RSS feeds Baton fetches directly). The universal
    /// podcast backend — works on every server, including Navidrome.
    let podcastSubscriptions = PodcastSubscriptionStore()
    /// Per-episode listening progress — resume position + played state for podcasts.
    let podcastProgress = PodcastProgressStore()
    /// User-defined webhook actions (e.g. "save transcript"), run per-item or over a selection.
    let webhookActions = WebhookActionStore()
    /// Cross-type "save for later" pins (songs, albums, podcasts, radio…), surfaced in Later.
    let pins = PinStore()

    /// Audio Baton made and kept — saved readings, and in time anything clipped out of what is
    /// playing. Surfaced in Clippings, and played through the ordinary player: a clipping's id is
    /// its file URL, which `MediaKind` already treats as `.localFile`.
    let clippings = ClippingStore()
    /// The Clippings filter's index (M8.9). Kept here so leaving Clippings does not throw away the
    /// folded text. The Mac's list searches a clipping's title, source and words.
    let clippingSearch = ClippingSearch(fields: MusicModel.clippingSearchFields)
    /// Tracks kept on this Mac only (Add Music, `specs/add-music.md`). Listed under
    /// Added Music; file URLs the ordinary player plays, outside every server action.
    let addedMusic = AddedMusicStore()

    /// The flow the Add Music sheet draws: the Baton server Settings configures, and the music
    /// server for the scan and the search after it.
    func makeLibraryImportFlow() -> LibraryImportFlow {
        LibraryImportFlow(
            store: addedMusic,
            server: { BearerGateway.configured().map { GatewayLibraryImport(gatewayURL: $0.url, token: $0.token) } },
            library: { try? NavidromeConfig.makeClient() })
    }
    static let clippingSearchFields: ClippingSearch.Fields = [.title, .source, .text]
    /// `baton.documents.enabled`, read live: the File menu, Clippings and the book
    /// renderer follow the Settings switch at once instead of at the next launch.
    let documentsSwitch = DefaultsSwitch(key: DocumentLibrary.enabledKey, defaultValue: true)
    /// Whether `documents` already follows the switch; until documents are first on, the
    /// library is not even created.
    @ObservationIgnored private var documentsFollowSwitch = false
    /// Documents sent from the iPhone with "Send to my Mac", picked up from the
    /// gateway while Documents is on. Lazy for the same reason as `documents`.
    @ObservationIgnored lazy var documentInbox = DocumentInbox(documentsOn: { [documentsSwitch] in documentsSwitch.isOn })
    /// Books narrated on this Mac, each chapter landing in `clippings` (document clippings, M3).
    /// Lazy, so nothing is created on disk while `baton.documents.enabled` is off.
    @ObservationIgnored lazy var documents: DocumentLibrary = {
        let library = DocumentLibrary(clippings: clippings)
        // A chapter whose audio leaves (Remove Download, a storage rule, Delete Book) leaves
        // the queue too, rather than playing on into a file that is gone.
        library.cleanup.dropFromQueue = { [music] ids in music.dropFromQueue(ids: Set(ids)) }
        // A book's cover changed: what is queued from it shows the new one.
        library.covers.playerArtwork = { [music] url, ids in music.setArtwork(url, forSongIDs: ids) }
        return library
    }()
    /// One-off spoken task summaries (the `speak_summary` MCP tool) + in-app banner state.
    let speech = SpeechPlaybackEngine()
    let interpretation = BatonInterpreterHub()
    /// Bounded, persisted history of spoken summaries, so any past one can be replayed. (Speech)
    let speechHistory = SpeechHistoryStore()
    /// Which agent is talking, per MCP connection — see SpeechSessionLabels.
    let speechLabels = SpeechSessionLabels()

    /// True while the "Spoken Summaries" window is the key (focused) window — set by
    /// `SpeechHistoryView`. When it is, that window shows the player inline in its detail pane, so
    /// the floating speaking HUD stays hidden to avoid a redundant duplicate card on top of it.
    /// The HUD's ambient role is untouched when the window isn't focused (or is closed).
    var summariesWindowIsForeground = false

    /// The history entry currently playing / most recently played, so the Spoken Summaries list can
    /// highlight it and the detail pane can show its metadata. Set both when replaying from the list
    /// and when a fresh summary is spoken (see `BatonMCPSpeakTools`).
    var nowPlayingSummaryID: SpeechHistoryStore.Entry.ID?

    /// The track whose info inspector is open (⌘I / "Get Info"). `MusicView` presents it as a sheet;
    /// any row or the now-playing surface sets it. Nil when closed.
    var inspectorSong: NavidromeSong?

    /// The track we're looking *outward* from ("Find more like this"). `MusicView` presents
    /// it as a sheet. Nil when closed, and never set at all unless the owner turned
    /// `ExternalDiscovery` on.
    var discoverySeed: NavidromeSong?

    /// The track being shared with someone outside the LAN ("Share…"). `MusicView` presents the
    /// composer as a sheet. Nil when closed.
    var shareSong: NavidromeSong?

    /// The album, playlist or song selection being shared as one link.
    /// `MusicView` presents `ShareCollectionSheet` for it. Nil when closed.
    var shareCollection: CollectionShareDraft?

    /// Clock-style Alarm and Timer that play a chosen item. Started by the app
    /// delegate at launch, never inside the test host.
    let alarms: MacAlarms

    /// A steady sound or mix for a chosen time, apart from the queue. Wired by
    /// the app delegate at launch, never inside the test host.
    /// The person's own sounds live in `Baton/Sound Machine` under the support folder
    /// Nothing there is removed except a sound the person deletes.
    let soundMachine = SoundMachinePlayer(store: SoundMachineStore(customDirectory: SoundMachineStore.defaultCustomDirectory))

    /// Re-synthesize and play a past spoken summary from history, in its original voice. Stops any
    /// current/paused utterance first so it starts *now* rather than queuing behind it — this is a
    /// deliberate user action (Replay / the pane's Play), not an agent's FIFO summary.
    func replaySpokenSummary(_ entry: SpeechHistoryStore.Entry) {
        nowPlayingSummaryID = entry.id
        // A reading is stopped at its source first, as Stop Speaking does: cancelling the engine
        // alone left the coordinator enqueuing sentences behind the replay.
        ReadAloudCoordinator.current?.stop()
        speech.cancel()
        Task { await SpeechSummaryReplay.play(entry, on: speech) }
    }

    /// Delete one summary from history, clearing the now-playing marker if it pointed at it.
    func deleteSpokenSummary(_ entry: SpeechHistoryStore.Entry) {
        if nowPlayingSummaryID == entry.id { nowPlayingSummaryID = nil }
        speechHistory.remove(entry)
    }

    /// Clear all spoken-summary history and the now-playing marker together.
    func clearSpokenSummaries() {
        nowPlayingSummaryID = nil
        speechHistory.clear()
    }

    /// EXPERIMENT (feat/audio-engine): opt-in AVAudioEngine deck for library streams.
    /// When the developer setting is on, `StreamingPlaybackController` routes library
    /// stream tracks to this deck — which is what makes the equalizer and the live
    /// now-playing bars work on *streamed* audio (the tap-based path never could).
    /// Podcasts, local files, downloads, and internet radio stay on AVPlayer. Read once
    /// at launch; toggling requires a relaunch (the Settings copy says so).
    static let experimentalEngineKey = "baton.music.experimentalEngine"
    @ObservationIgnored private(set) var engineBridge: EngineDeckBridge?

    /// Retained so the audio-mix closure keeps a strong reference to the tap processor.
    @ObservationIgnored private let eqProcessor: AudioEQProcessor
    /// Band levels from the playback tap, driving the now-playing bars.
    var audioLevels: AudioLevelMonitor { .shared }
    /// Ducks the music transport while a spoken summary plays (owned here; the engine holds it
    /// weakly).
    @ObservationIgnored private let speechDucker: ControllerSpeechDucker

    /// The single composition root: `environment` decides production-vs-test config once and is
    /// threaded to the player + equalizer (the stores that persist state / touch the system), so no
    /// store sniffs the runtime for itself. Tests can build `MusicModel(environment: .testing)`;
    /// the default auto-detects.
    init(environment: BatonEnvironment = .current) {
        music = StreamingPlaybackController(environment: environment)
        alarms = MacAlarms(player: music)
        musicEqualizer = MusicEqualizer(environment: environment)
        eqProcessor = AudioEQProcessor(coefficients: musicEqualizer.coefficients, levels: AudioLevelMonitor.shared.snapshot)
        scrobbler = ScrobbleService(listenBrainz: musicScrobbler, lastfm: musicLastFM, localArchive: musicHistory)
        queueHandoff = QueueHandoff(controller: music)
        // Server-side podcast episodes carry opaque Subsonic ids, so the id-only default can't
        // spot them; teach the scrobbler to consult the registry too or episodes scrobble as music.
        scrobbler.isPodcast = { [podcastProgress] song in
            MusicModel.isPodcastEpisode(song) || podcastProgress.isServerEpisode(song.id)
        }
        // Radio ducks the library transport while a station is on the air, routes the media
        // keys while it holds the output, and gives it back when a library track starts.
        internetRadio.bind(to: music)
        // A spoken summary ducks the library transport so it's audible over the music.
        speechDucker = ControllerSpeechDucker(controller: music)
        speech.ducking = speechDucker
        // Downloads LRU eviction ranks by last-played time from history.
        MusicDownloadStore.shared.lastPlayedProvider = { [musicHistory] in musicHistory.lastPlayedByID() }
        musicLibrary.playlistsChanged = { PlaylistIDCache.shared.reset() }
        wire()
        // EXPERIMENT: attach the AVAudioEngine deck when the developer setting is on.
        // Never under test (the suites build their own pipelines), and a failed audio
        // engine start (no output device) degrades to plain AVPlayer with no seam.
        if !environment.isTesting,
           BatonStorage.defaults.bool(forKey: Self.experimentalEngineKey),
           let bridge = try? EngineDeckBridge.deviceBridge() {
            engineBridge = bridge
            music.attachEngineDeck(bridge)
            // The bars read the same snapshot the tap processor would fill — the engine's
            // tap simply becomes the writer while the deck owns playback.
            bridge.startMetering(into: AudioLevelMonitor.shared.snapshot)
            pushEQToEngineAndKeepWatching()
        }
        // Restore the persisted queue (paused, at the saved position) so relaunch picks up
        // where the user left off. After wire() so track-start side effects are connected;
        // restoreQueue itself never auto-plays.
        music.restoreQueue()
        // Clippings are read at launch, not on first visit: whether the window can show its
        // sections without a music server depends on whether there are any (F1). A directory
        // listing and a sidecar per clipping.
        if !environment.isTesting { clippings.loadIfNeeded() }
        // Resume a book left rendering when Baton quit, and from then on start and stop with
        // the Documents switch (M1–M3).
        if !environment.isTesting {
            if documentsSwitch.isOn { followDocumentsSwitch() }
            documentsSwitch.onChange { [weak self] on in
                guard let self, on, !self.documentsFollowSwitch else { return }
                self.followDocumentsSwitch()
            }
        }
    }

    /// Create the library (if it is not yet), start it, and hand it the switch, so turning
    /// documents off stops it and on again resumes it.
    private func followDocumentsSwitch() {
        documentsFollowSwitch = true
        documents.follow(documentsSwitch)
        documents.start(force: true)
        documentInbox.start()
        documentsSwitch.onChange { [weak self] on in
            guard let self else { return }
            if on { self.documentInbox.start() } else { self.documentInbox.stop() }
        }
    }

    /// The active Navidrome server changed. Subsonic ids are per-server, so the transport queue,
    /// now-playing item, and the library's browse/rating caches all belong to the *previous*
    /// server and would resolve wrong (or fail) against the new one. Stop and clear the transport,
    /// then reset the library; callers reload from the new server afterwards. Podcasts, radio, and
    /// pins are URL/RSS-based (server-independent) and are intentionally left untouched.
    ///
    func handleActiveServerChanged() {
        music.stop()
        music.clearQueue()
        musicLibrary.resetForServerChange()
    }

    /// Make `id` the active server and re-point the library at it, then reload its albums. If this
    /// is a real switch (the active server actually changed) the previous server's queue + caches
    /// are cleared first via `handleActiveServerChanged`; a no-op re-select — e.g. saving a
    /// credential edit to the already-active server — keeps the queue and just refreshes the
    /// cached connection so nothing playing is disrupted.
    func selectServer(id: UUID) async {
        await selectServer(id: id, previousActiveID: NavidromeConfig.activeServerID())
    }

    /// The same, told what the active server was *before* the caller changed anything.
    ///
    /// `addServer` makes its new server active when none was, so by the time a first-run
    /// connect reached the plain `selectServer` the comparison was already false and the
    /// queue was never cleared. For a genuinely new user the queue is empty and nothing
    /// showed; any path that leaves a queue behind with no active server (removing every
    /// server, a restore) carried it into the new connection, where every id resolves against
    /// the wrong library. Callers that add a server capture the id first and pass it here.
    func selectServer(id: UUID, previousActiveID: UUID?) async {
        let changed = previousActiveID != id
        NavidromeConfig.setActiveServer(id: id)
        if changed {
            handleActiveServerChanged()
        } else {
            musicLibrary.refreshConnection()
        }
        clearStalePlaybackError()
        await musicLibrary.loadAlbums()
    }

    /// Drop a playback error that has outlived the thing it described.
    ///
    /// The now-playing bar renders `state == .error(...)` as a yellow banner on every screen.
    /// A first-run user starts with "No music server is configured", connects successfully,
    /// and is then told on every tab, permanently, that no server is configured — until they
    /// press Retry or start a track. The banner was true when it was written and nothing
    /// re-evaluated it.
    ///
    /// `handleActiveServerChanged` already clears it as a side effect of `stop()`, but only on
    /// a *real* switch, and first-run connect is not one: `addServer` has already made the new
    /// server active, so `selectServer` takes the no-op branch. So this is called on both
    /// paths rather than left to the branch that happens to reach it.
    ///
    /// Only when the transport is in `.error` — `stop()` on a playing queue would be a
    /// surprising thing for saving a credential edit to do.
    func clearStalePlaybackError() {
        if case .error = music.state { music.stop() }
    }

    /// UserDefaults flag (default true): remove a podcast episode's download once finished.
    static let autoRemoveFinishedKey = "tonebox.podcast.autoRemoveFinished"

    /// A client-side podcast episode plays with its enclosure URL as its id (an absolute
    /// http(s) string); library tracks use Subsonic ids. That distinction is enough to route
    /// resume/progress to podcasts only. Delegates to the typed `NavidromeSong.mediaKind`.
    ///
    /// Note this is the *id-only* test: it cannot see server-side podcast episodes, whose ids are
    /// opaque Subsonic ids. Use the instance method `isPodcast(_:)` for anything that must treat
    /// both podcast backends alike.
    static func isPodcastEpisode(_ song: NavidromeSong) -> Bool {
        song.isPodcastEpisode
    }

    /// True for a podcast episode from **either** backend — a client-side RSS enclosure (known
    /// from its id) or a server-side episode (known from the registry the Podcasts screen fills).
    /// Resume, progress, and scrobble-exclusion all key off this so the two backends behave
    /// identically; see [[baton-podcasts]].
    func isPodcast(_ song: NavidromeSong) -> Bool {
        Self.isPodcastEpisode(song) || podcastProgress.isServerEpisode(song.id)
    }

    /// Wire the stores together — continuous radio, history + scrobbling on track start,
    /// scrobble submission, and the equalizer audio-mix tap. Moved verbatim from `AppModel`.
    private func wire() {
        // Continuous radio (autoplay): when the queue runs dry, pull "more like this".
        music.relatedProvider = { [musicLibrary, musicRadioBans] song in
            musicRadioBans.filtered(await musicLibrary.similarSongs(seedID: song.id))
        }
        // Log every track start to history + ping "now playing" to the scrobblers.
        // Stopping an on-air station is the transport's own rule now (`stopOnAirStation`),
        // so both apps get it — this hook only has to do the bookkeeping.
        music.onTrackStarted = { [weak self, scrobbler, music] song in
            scrobbler.nowPlaying(song)
            // "Last played" on a book chapter, for the book row and the storage rules.
            if let clippings = self?.clippings, let item = clippings.item(forSongID: song.id), item.clipping.isBookChapter {
                clippings.setLastPlayed(id: item.id)
            }
            // Feed the now-playing bars. The live tap only works for file-based items —
            // HTTP-streamed items never invoke it (platform behaviour) — so streamed
            // tracks are analyzed offline from a bounded side-fetch of the same bytes,
            // and the bars read the envelope at the playhead. Downloaded files are
            // analyzed in place; podcasts are skipped (episode URLs are third-party
            // bandwidth, and the tap covers their downloaded copies).
            // EXPERIMENT: with the engine deck attached, streamed library tracks are
            // metered LIVE by the engine's tap — the offline side-fetch would burn a
            // second download to compute what the tap already measures. Downloaded
            // files still play on AVPlayer only when the deck is absent, so the
            // envelope path remains for the non-experimental configuration.
            if AudioLevelMonitor.shared.isEnabled, !Self.isPodcastEpisode(song), self?.engineBridge == nil {
                if let local = MusicDownloadStore.shared.localURL(for: song.id) {
                    Task { await TrackLevelTimeline.analyzeLocal(id: song.id, url: local) }
                } else if let stream = try? NavidromeConfig.makeClient().streamURL(songID: song.id) {
                    Task { await TrackLevelTimeline.analyzeStream(id: song.id, url: stream) }
                }
            }
            // Profile what a track sounds like, whenever a copy of it is already on disk.
            //
            // This is the backfill the mood mixes need, and it is deliberately opportunistic:
            // it never fetches. A profile is three numbers that matter later, so spending a
            // transfer on one would be a bad trade — but a downloaded track, or the copy the
            // gapless prefetcher left behind on the way here, is free to read. Over normal
            // listening that covers most of what anyone actually plays.
            //
            // Podcasts are excluded for the same reason they are excluded above: an episode
            // is not library music and nothing will ever build a mix from one.
            if !Self.isPodcastEpisode(song) {
                let local = MusicDownloadStore.shared.localURL(for: song.id)
                    ?? music.prefetchedLocalURL(for: song.id)
                if let local {
                    Task { await SonicProfileStore.shared.analyzeLocal(id: song.id, url: local) }
                }
            }
        }
        AudioLevelMonitor.shared.playheadProvider = { [music] in
            (music.nowPlaying?.id, music.currentTime, music.state == .playing)
        }
        // Local listening history is recorded at the *threshold* (via ScrobbleService.completed),
        // not at track start, so it counts only tracks you actually listened to — matching the
        // external scrobblers instead of over-counting skips.
        // Podcast resume: when a podcast episode starts, hand the player its saved offset so it
        // picks up where you left off. Library tracks (non-URL ids) never resume.
        // A book chapter resumes at the synced position the same way (document clippings, M3.5).
        // Speech plays at the spoken-items speed, music always at 1×: podcast
        // episodes, server-side episodes, and the clippings Baton made (book chapters, readings).
        music.isSpokenItem = { [podcastProgress, clippings] song in
            Self.isPodcastEpisode(song) || podcastProgress.isServerEpisode(song.id)
                || clippings.item(forSongID: song.id) != nil
        }
        music.resumeOffsetProvider = { [podcastProgress, clippings] song in
            if MediaKind(id: song.id) == .localFile {
                return BookPlayback.resumeOffset(for: song, clippings: clippings)
            }
            guard Self.isPodcastEpisode(song) || podcastProgress.isServerEpisode(song.id) else { return nil }
            return podcastProgress.resumeOffset(id: song.id)
        }
        // A book plays on into the chapters still being made, here or on the home server, in
        // reading order, and stops with the reason at a chapter that cannot come.
        music.continuationSource = BookContinuation(clippings: clippings, chapters: { [weak self] documentID in
            guard let self, self.documentsSwitch.isOn else { return nil }
            let library = self.documents
            guard let book = library.shelf.first(where: { $0.documentID == documentID }) else { return nil }
            return BookPlayback.continuationChapters(of: book, hasJob: library.job(forDocument: documentID) != nil,
                                                     canGetBack: library.getBackTitle(book) != nil,
                                                     homeServerProblem: library.homeServerProblem)
        }, fetch: { [weak self] documentID, index in
            guard let self else { return }
            let library = self.documents
            guard let book = library.shelf.first(where: { $0.documentID == documentID }) else { return }
            if book.chapters.first(where: { $0.index == index })?.state == .removed {
                try? await library.getBack(book, chapters: [index])
            } else if book.madeOn == .homeServer {
                await library.refreshHomeServer()
            } else {
                library.refresh()
            }
        })
        // Podcast progress: persist position periodically + at end. When an episode crosses
        // into "played", auto-remove its download (storage hygiene, opt-out via UserDefaults).
        music.onProgressUpdate = { [weak self, podcastProgress, clippings] song, time, duration in
            // A book chapter: the position goes in the shared ledger (so the phone opens the book
            // there), and the end of the last chapter finishes the book.
            if MediaKind(id: song.id) == .localFile {
                guard let self, let documentID = clippings.item(forSongID: song.id)?.clipping.documentID else { return }
                let count = self.documentsSwitch.isOn ? self.documents.job(forDocument: documentID)?.summary.chapters.count : nil
                if let finished = BookPlayback.record(song, time: time, duration: duration,
                                                      chapterCount: count, clippings: clippings) {
                    Task { await self.documents.markFinished(documentID: finished) }
                }
                return
            }
            guard Self.isPodcastEpisode(song) || podcastProgress.isServerEpisode(song.id) else { return }
            podcastProgress.record(id: song.id, position: time, duration: duration)
            // Auto-remove the download only when the episode actually reaches its end (the
            // end-of-track handler reports time == duration) — NOT at the 97%-played mark, so a
            // long episode isn't deleted with minutes still to play.
            let reachedEnd = duration > 1 && time >= duration - 1
            if reachedEnd, BatonStorage.defaults.object(forKey: Self.autoRemoveFinishedKey) as? Bool ?? true {
                MusicDownloadStore.shared.delete(song.id)
            }
        }
        // Cross-device handoff: save the queue server-side whenever playback pauses, so
        // the iPhone can offer "continue where you left off" mid-track (and vice versa).
        music.onPause = { [queueHandoff] in
            guard !BatonEnvironment.current.isTesting else { return }
            queueHandoff.saveNow()
        }
        // Record a completed listen once a track passes the scrobble threshold. `startedAt`
        // is when the track began — the canonical scrobble timestamp.
        music.onScrobbleEligible = { [scrobbler] song, startedAt in
            scrobbler.completed(song, startedAt: startedAt)
        }
        // Report how much of the track actually played, once it's left. The scrobble above fires
        // at a fixed threshold part-way in, so it says a track was *started*, never how far it
        // got — and nothing server-side can tell, because a long track buffers completely within
        // minutes however briefly you stay. Best-effort: a failure never affects playback.
        music.onListenFinished = { song, listened, duration in
            guard !BatonEnvironment.current.isTesting, NavidromeConfig.isConfigured else { return }
            Task {
                try? await NavidromeConfig.makeClient().reportListen(
                    id: song.id,
                    listenedSeconds: Int(listened.rounded()),
                    trackDuration: duration > 0 ? Int(duration.rounded()) : song.duration
                )
            }
        }
        // Attach/detach the audio-mix tap on each loaded item; re-apply when toggled.
        //
        // The tap serves two readers: the equalizer filters through it, and the now-playing
        // bars read band levels off it. It attaches if *either* wants it — gating on the EQ
        // alone left the meter dead for everyone who never opened the equalizer.
        music.configureAudioMix = { [musicEqualizer, eqProcessor] item in
            guard musicEqualizer.isEnabled || AudioLevelMonitor.shared.isEnabled else { item.audioMix = nil; return }
            Task { @MainActor in
                if let track = try? await item.asset.loadTracks(withMediaType: .audio).first {
                    item.audioMix = eqProcessor.makeAudioMix(for: track)
                }
            }
        }
        musicEqualizer.onToggle = { [music] in music.refreshAudioMix() }

        // First run only (once there's enough listen history): set playback defaults
        // — gapless vs crossfade + autoplay — from how you actually listen. Guarded by
        // a flag so it never re-overrides a setting you later change yourself.
        MusicPersonalization.applyFirstRunIfNeeded(self)
    }

    /// EXPERIMENT: keep the engine deck's EQ in lockstep with `MusicEqualizer`.
    ///
    /// The tap-based path publishes coefficients the render tap pulls; the engine's EQ is
    /// an `AVAudioUnitEQ` that wants the *bands* pushed. Observation tracking re-pushes on
    /// every band edit or enable/disable — which is also what makes the toggle live with
    /// no stream reload on the engine path (`refreshAudioMix` deliberately no-ops there).
    private func pushEQToEngineAndKeepWatching() {
        guard let bridge = engineBridge else { return }
        let apply = { [musicEqualizer] in
            bridge.applyEQ(bands: musicEqualizer.bands, enabled: musicEqualizer.isEnabled)
        }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.pushEQToEngineAndKeepWatching() }
        }
    }
}

/// Ducks the library transport for the duration of a spoken summary by acquiring a
/// `StreamingPlaybackController` audio-focus duck token on begin and releasing it on end, so a
/// summary is audible over lowered music and the exact prior level is restored after. Holds the
/// token between the paired calls; begin is idempotent while a duck is already held.
@MainActor
final class ControllerSpeechDucker: SpeechDucking {
    private let controller: StreamingPlaybackController
    private var token: StreamingPlaybackController.AudioFocusToken?

    init(controller: StreamingPlaybackController) { self.controller = controller }

    func beginSpeechDuck() {
        guard token == nil else { return }
        token = controller.acquireAudioFocusDuck(owner: "baton.speech", toPercent: controller.duckPercent)
    }

    func endSpeechDuck() {
        guard let token else { return }
        _ = controller.releaseAudioFocus(token)
        self.token = nil
    }
}
