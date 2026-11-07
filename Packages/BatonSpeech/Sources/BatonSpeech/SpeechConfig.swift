import BatonSubsonicKit
import Foundation

/// Configuration for Baton's self-hosted speech services: the TTS side (`speak_summary` — where
/// the voices live, how task categories map to them, how a summary is delivered) and the ASR side
/// (track transcription — where Whisper lives and whether it may be used at all).
///
/// Third leaf of the module-boundary split (after BatonDSP + BatonSubsonicModels): the
/// speech config + service layer, extracted so it has no dependency on the app. The playback
/// engine + notifier stay in the app (they tie into MusicModel); this is the pure part.
///
/// Mirrors `NavidromeConfig`'s shape — a caseless `enum` over `UserDefaults` (injectable
/// for tests), with `tonebox.*` keys. Hosts are empty until the person enters one
/// (`specs/self-hosted-services-gating.md`, O3): an empty host means "not set up", and every
/// caller treats it as that rather than as an address to try. The localhost addresses below are
/// placeholder text for the fields and the one-time migration's candidates, never a value.
public enum SpeechConfig {
    // MARK: - Keys
    static let kokoroHostKey = "tonebox.speech.kokoroBaseURL"
    static let chatterboxHostKey = "tonebox.speech.chatterboxBaseURL"
    static let whisperHostKey = "tonebox.speech.whisperBaseURL"
    static let whisperModelKey = "tonebox.speech.whisperModel"
    static let transcriptionEnabledKey = "tonebox.speech.transcriptionEnabled"
    static let voiceMapKey = "tonebox.speech.voiceMap"
    static let fallbackEnabledKey = "tonebox.speech.fallbackEnabled"
    static let allowAutoPlayKey = "tonebox.speech.allowAutoPlay"
    static let announceImmediatelyKey = "tonebox.speech.announceImmediately"
    static let alertNotificationKey = "tonebox.speech.alertNotification"
    static let alertBannerKey = "tonebox.speech.alertBanner"
    static let bluetoothWarmupKey = "tonebox.speech.bluetoothWarmup"
    static let engineLingerKey = "tonebox.speech.engineLinger"
    static let favouriteVoicesKey = "tonebox.speech.favouriteVoices"        // 0.17.4 only
    /// Public so the migration test can plant a 0.17.4 pin map to migrate from.
    public static let legacySessionVoicesKey = "tonebox.speech.sessionVoices"   // 0.17.4 only
    static let sessionVoicesKey = "tonebox.speech.sessionVoiceList"
    /// Maximum characters accepted by speak_summary — a summary, not an essay. Beyond this
    /// the tool errors rather than reading a 50 KB blob aloud.
    public static let maxSummaryChars = 2000

    /// Overridable in tests; `.standard` in production.
    nonisolated(unsafe) public static var defaults: UserDefaults = BatonStorage.defaults

    // MARK: - Engine + resolved voice
    public enum Engine: String, Sendable { case kokoro, chatterbox }

    /// A resolved voice: which engine to call and the voice id to send.
    public struct Voice: Equatable, Sendable {
        public var engine: Engine
        public var voice: String

        public init(engine: Engine, voice: String) {
            self.engine = engine
            self.voice = voice
        }
    }

    // MARK: - Hosts

    /// What a field shows when it is empty: where each server listens when it runs on this Mac.
    /// Placeholder text and the migration's candidates only. Nothing reads these as an address
    /// to send a request to (O3).
    public static let kokoroPlaceholder = "http://127.0.0.1:8880"
    public static let chatterboxPlaceholder = "http://127.0.0.1:8004"
    public static let whisperPlaceholder = "http://127.0.0.1:8001"

    public static func placeholder(for engine: Engine) -> String {
        switch engine {
        case .kokoro: return kokoroPlaceholder
        case .chatterbox: return chatterboxPlaceholder
        }
    }

    /// The stored address, or `""` when nobody has entered one. Empty is "not set up": synthesis
    /// goes straight to the system voice and Settings probes nothing.
    public static var kokoroBaseURL: String {
        get { defaults.string(forKey: kokoroHostKey) ?? "" }
        set { defaults.set(newValue, forKey: kokoroHostKey) }
    }
    public static var chatterboxBaseURL: String {
        get { defaults.string(forKey: chatterboxHostKey) ?? "" }
        set { defaults.set(newValue, forKey: chatterboxHostKey) }
    }

    public static func baseURL(for engine: Engine) -> String {
        switch engine {
        case .kokoro: return kokoroBaseURL
        case .chatterbox: return chatterboxBaseURL
        }
    }

    /// Whether the person has entered an address for this engine.
    ///
    /// The getters used to hand back a localhost placeholder when nothing was stored, and this
    /// was how Settings told "never set up" from "set up and broken". They are empty now, so
    /// this is the same as a non-blank address; it stays the one question callers ask, because
    /// a blank or whitespace-only value is "not set up" too.
    ///
    /// A stored loopback address counts: `127.0.0.1:8880` is exactly where somebody running
    /// Kokoro on this machine would put it, so comparing against the placeholder would call a
    /// real, working setup unconfigured.
    public static func hasStoredHost(for engine: Engine) -> Bool {
        let key = switch engine {
        case .kokoro: kokoroHostKey
        case .chatterbox: chatterboxHostKey
        }
        let stored = defaults.string(forKey: key) ?? ""
        return !stored.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - One-time loopback migration (O3)

    /// Set once the migration has run, whatever it found, so it never probes again.
    static let loopbackMigrationKey = "baton.migration.speechLoopbackHosts.v1"

    /// Keys only an install that has launched before carries. `baton.migration.legacyKeys.v1`
    /// is written on every launch since 2026-08; the Navidrome keys cover anything older.
    static let priorLaunchMarkers = [
        "baton.migration.legacyKeys.v1", "tonebox.navidrome.servers", "tonebox.navidrome.url",
    ]

    /// One address the migration may keep: the key it would fill, the loopback address, and the
    /// paths that prove a server of the right kind is listening there.
    public struct LoopbackCandidate: Equatable, Sendable {
        public let key: String
        public let address: String
        public let probePaths: [String]

        public var probeURLs: [URL] {
            probePaths.compactMap { URL(string: address + $0) }
        }
    }

    /// Whether Baton has run in this preferences domain before. Read it before anything at
    /// launch writes a key, or a fresh install looks like an old one.
    public static func looksLikeExistingInstall(_ defaults: UserDefaults? = nil) -> Bool {
        let store = defaults ?? self.defaults
        return priorLaunchMarkers.contains { store.object(forKey: $0) != nil }
    }

    /// The hosts an existing Mac was relying on without having stored them.
    ///
    /// Until O3 an empty key read as a loopback address, so a Mac whose Kokoro, Chatterbox or
    /// Whisper ran on this machine worked with nothing stored. Empty defaults would silently
    /// turn that setup off; this finds the keys that are absent so the launch can check each
    /// loopback address once and keep only the ones that answer.
    ///
    /// Empty, and the migration marked done, on a fresh install (nothing to keep, and a fresh
    /// install probes nothing), on iOS (the phone never ran these), and once it has run.
    /// A key that is present, including an empty string somebody cleared, is never touched,
    /// and neither is any non-loopback address already stored.
    public static func loopbackMigrationCandidates(isExistingInstall: Bool) -> [LoopbackCandidate] {
        guard !defaults.bool(forKey: loopbackMigrationKey) else { return [] }
        #if os(macOS)
        let all = [
            LoopbackCandidate(key: kokoroHostKey, address: kokoroPlaceholder, probePaths: ["/v1/audio/voices"]),
            LoopbackCandidate(key: chatterboxHostKey, address: chatterboxPlaceholder, probePaths: ["/v1/audio/voices"]),
            LoopbackCandidate(key: whisperHostKey, address: whisperPlaceholder, probePaths: ["/v1/models", "/models/list"]),
        ]
        let pending = isExistingInstall ? all.filter { defaults.object(forKey: $0.key) == nil } : []
        #else
        let pending: [LoopbackCandidate] = []
        #endif
        if pending.isEmpty { defaults.set(true, forKey: loopbackMigrationKey) }
        return pending
    }

    /// Store each candidate whose loopback address answers, then mark the migration done.
    /// Returns the keys it stored. A key that gained a value while the probe ran is left as the
    /// person set it.
    @discardableResult
    public static func finishLoopbackMigration(
        _ candidates: [LoopbackCandidate],
        answers: @Sendable (URL) async -> Bool = { await loopbackAnswers($0) }
    ) async -> [String] {
        var stored: [String] = []
        for candidate in candidates {
            var answered = false
            for url in candidate.probeURLs where !answered {
                answered = await answers(url)
            }
            guard answered, defaults.object(forKey: candidate.key) == nil else { continue }
            defaults.set(candidate.address, forKey: candidate.key)
            stored.append(candidate.key)
        }
        defaults.set(true, forKey: loopbackMigrationKey)
        if !stored.isEmpty {
            speechLog.notice("kept \(stored.count, privacy: .public) speech server address(es) that answered on this Mac")
        }
        return stored
    }

    /// Whether a server on this Mac answers `url` with a 2xx within two seconds. A loopback
    /// server answers in milliseconds or not at all.
    public static func loopbackAnswers(_ url: URL, session: URLSession = .shared) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200 ... 299).contains(http.statusCode)
    }

    // MARK: - Transcription (ASR)

    /// Where the self-hosted Whisper lives, or `""` when nobody has entered one, on every
    /// platform (O3). The Mac used to read `127.0.0.1:8001` when nothing was stored, so a fresh
    /// Mac's Settings probed it and reported it unreachable; the one-time migration keeps that
    /// address for a Mac where Whisper actually answers there.
    public static var whisperBaseURL: String {
        get { defaults.string(forKey: whisperHostKey) ?? "" }
        set { defaults.set(newValue, forKey: whisperHostKey) }
    }

    /// Model id sent with each transcription request. Servers differ — `faster-whisper`
    /// deployments commonly answer to `whisper-1` for OpenAI compatibility, but a host may
    /// expose `large-v3` directly, so this is a setting rather than a constant.
    public static var whisperModel: String {
        get {
            let stored = defaults.string(forKey: whisperModelKey) ?? ""
            return stored.isEmpty ? "whisper-1" : stored
        }
        set { defaults.set(newValue, forKey: whisperModelKey) }
    }

    /// Whether Baton may transcribe at all. **Off by default**, and deliberately not inferred
    /// from "a host happens to be set": transcription ships audio off the device to a server,
    /// which is a different promise from playing it, and the person makes that call once,
    /// explicitly.
    public static var transcriptionEnabled: Bool {
        get { defaults.object(forKey: transcriptionEnabledKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: transcriptionEnabledKey) }
    }

    /// True when transcription is switched on *and* pointed somewhere real. The UI asks this
    /// rather than the two flags separately, so an enabled-but-unconfigured state can't offer
    /// a button that always fails.
    public static var isTranscriptionConfigured: Bool {
        guard transcriptionEnabled else { return false }
        let host = whisperBaseURL.trimmingCharacters(in: .whitespaces)
        guard let comps = URLComponents(string: host), comps.host != nil else { return false }
        return true
    }

    /// When a self-hosted TTS host is unreachable, fall back to the built-in macOS voice
    /// (`AVSpeechSynthesizer`) so a summary is always spoken. On by default.
    public static var fallbackEnabled: Bool {
        get { defaults.object(forKey: fallbackEnabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: fallbackEnabledKey) }
    }

    // MARK: - Bluetooth wake-up

    /// Seconds of near-silence held before an utterance when the output is **Bluetooth** and
    /// the audio graph was cold.
    ///
    /// A Bluetooth link drops to standby with nothing playing, and takes a moment to come
    /// back — which is otherwise spent eating the first word of the summary. The padding is
    /// scheduled ahead of the speech on the same player node, so it is consumed only once the
    /// device is genuinely rendering: this is "first render **plus** a floor", not a blind
    /// sleep. The floor exists because CoreAudio reports a device as running before the
    /// speaker's amplifier has unmuted, and that last part is invisible from the Mac.
    ///
    /// A setting rather than a constant because speakers differ by more than a factor of two.
    /// Zero disables the padding. `speechLog` reports the measured wake-up after each cold
    /// Bluetooth start, so this can be set from evidence instead of taste.
    public static var bluetoothWarmup: TimeInterval {
        get {
            guard defaults.object(forKey: bluetoothWarmupKey) != nil else { return 0.7 }
            return min(max(defaults.double(forKey: bluetoothWarmupKey), 0), 5)
        }
        set { defaults.set(min(max(newValue, 0), 5), forKey: bluetoothWarmupKey) }
    }

    /// Seconds to leave the speech graph running after an utterance ends, **Bluetooth only**.
    ///
    /// Speech has its own engine precisely so nothing renders between summaries, and on wired
    /// or built-in output that stays true — there is no wake-up to amortise, so the linger is
    /// not applied at all. Over Bluetooth the trade reverses: tearing the graph down returns
    /// the link to standby, so a burst of summaries (a turn ending, then a permission prompt)
    /// would pay the wake-up once each. Holding the graph for a short window pays it once.
    ///
    /// Zero restores the original always-teardown behaviour.
    public static var engineLinger: TimeInterval {
        get {
            guard defaults.object(forKey: engineLingerKey) != nil else { return 25 }
            return min(max(defaults.double(forKey: engineLingerKey), 0), 300)
        }
        set { defaults.set(min(max(newValue, 0), 300), forKey: engineLingerKey) }
    }

    /// Whether an agent may make speech play immediately (`mode:"auto"`) without a
    /// confirmation. Off by default: an auto-play summary is otherwise an audio-spam /
    /// social-engineering vector if the MCP token leaks. When off, `auto` is
    /// downgraded to a banner.
    public static var allowAutoPlay: Bool {
        get { defaults.object(forKey: allowAutoPlayKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: allowAutoPlayKey) }
    }

    // MARK: - Delivery

    /// The concrete set of actions to take for one spoken summary. More than one can be true —
    /// e.g. speak immediately AND post a notification so there's a record you can replay. This
    /// is why delivery is modelled as independent surfaces, not one mutually-exclusive mode.
    public struct DeliveryPlan: Equatable, Sendable {
        /// Play the audio right away, without waiting for a Play tap.
        public var speakNow: Bool
        /// Post a macOS notification with a Play action.
        public var notify: Bool
        /// Show an in-app banner with a Play button.
        public var banner: Bool

        public init(speakNow: Bool, notify: Bool, banner: Bool) {
            self.speakNow = speakNow
            self.notify = notify
            self.banner = banner
        }
    }

    /// **Primary** timing choice. `false` (default) = *let the agent decide* — a summary waits
    /// and reaches you through your chosen alert surfaces, and the agent may speak it immediately
    /// only if `allowAutoPlay` is on. `true` = *announce immediately* — always speak it as soon
    /// as the audio is ready (your own opt-in, so it isn't subject to the auto-play gate).
    public static var announceImmediately: Bool {
        get { defaults.object(forKey: announceImmediatelyKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: announceImmediatelyKey) }
    }

    /// Alert surface (applies under **either** primary): post a macOS notification with a Play
    /// action. On by default — this matches the old default delivery of `notify`.
    public static var alertWithNotification: Bool {
        get { defaults.object(forKey: alertNotificationKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: alertNotificationKey) }
    }

    /// Alert surface (applies under **either** primary): show an in-app banner with a Play button.
    public static var alertWithBanner: Bool {
        get { defaults.object(forKey: alertBannerKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: alertBannerKey) }
    }

    /// Resolve the concrete delivery plan for one summary from the primary timing choice, the
    /// auto-play gate, and the two alert surfaces. The two surfaces apply under **both** primaries
    /// (as a live alert while waiting, or a replayable record after immediate playback):
    ///
    /// - **Announce immediately**: speak now; plus any checked alert surfaces.
    /// - **Let the agent decide**: the agent may speak now only if it asked (`mode:"auto"`) *and*
    ///   `allowAutoPlay` is on — otherwise the summary waits; either way it surfaces
    ///   through the checked alerts. The agent's notify-vs-banner choice defers to the user's
    ///   surfaces: the agent owns *timing*, the user owns *where it shows*.
    ///
    /// One invariant: a summary must always be reachable, so if nothing would surface it, a
    /// banner is kept on. Pure + unit-tested.
    public static func deliveryPlan(
        announceImmediately: Bool,
        allowAgentAutoPlay: Bool,
        notification: Bool,
        banner: Bool,
        requestedMode: String
    ) -> DeliveryPlan {
        // Speak now if the user forces it, or the agent asked to and is permitted to.
        let speakNow = announceImmediately || (requestedMode == "auto" && allowAgentAutoPlay)
        var plan = DeliveryPlan(speakNow: speakNow, notify: notification, banner: banner)
        if !plan.speakNow, !plan.notify, !plan.banner { plan.banner = true } // keep it reachable
        return plan
    }

    // MARK: - Category → voice map
    /// Values are `"engine:voice"` specs (e.g. `"kokoro:af_bella"`, `"chatterbox:Emily.wav"`).
    /// Ships with sensible defaults; a stored map (edited in Settings) overrides.
    static let defaultVoiceMap: [String: String] = [
        "default": "kokoro:af_heart",    // warm US female — the everyday voice
        "research": "kokoro:af_bella",   // clear US female
        "deploy": "kokoro:am_michael",   // steady US male
        "ops": "kokoro:am_fenrir",       // deeper US male
        "alert": "kokoro:af_nova",       // bright US female — cuts through
        "premium": "chatterbox:Emily.wav", // natural, cloned-quality
        "es": "kokoro:ef_dora",          // Spanish female
    ]

    // MARK: - A voice per agent

    /// One row of the voice list: a label you type, and the voice it speaks in.
    ///
    /// The label is normally a project name — whatever the agent sends as `session` — but it
    /// is free text, so "night build" or "the noisy one" work just as well. Order is the
    /// user's; matching does not depend on it.
    public struct SessionVoice: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var label: String
        /// An `"engine:voice"` spec, the same shape the category map stores.
        public var voice: String

        public init(id: UUID = UUID(), label: String, voice: String) {
            self.id = id
            self.label = label
            self.voice = voice
        }
    }

    /// Voices that unlisted agents draw from.
    ///
    /// Any voice the list already uses is removed from this before choosing, which is what
    /// makes "some other voice" true: a project you named never shares its sound with one you
    /// did not. Kept deliberately varied — the whole job is telling one from another in a
    /// single word heard from across a room.
    public static let unlistedVoicePool: [String] = [
        "kokoro:af_heart", "kokoro:am_michael", "kokoro:af_nova", "kokoro:am_fenrir",
        "kokoro:bf_emma", "kokoro:am_puck", "kokoro:af_sky", "kokoro:bm_george",
    ]

    /// Versioned backing for the agent voice list (S-F14).
    ///
    /// A list somebody typed, one line per project, and nothing can re-derive it. It was a bare
    /// JSON blob under one key read with a `try?`, so a damaged blob read as "no list" and every
    /// agent quietly fell back to the unlisted pool while the next edit wrote the empty list
    /// over it. `load` still adopts the old bare array, so an upgrade keeps the list.
    static var sessionVoiceStore: VersionedStore<[SessionVoice]> {
        VersionedStore<[SessionVoice]>(backing: .defaults(defaults, key: sessionVoicesKey),
                                       currentVersion: 1, log: speechLog)
    }

    /// Versioned backing for the category-to-voice map (S-F14). Same shape, same reasoning:
    /// a damaged blob used to be indistinguishable from "never customised".
    static var voiceMapStore: VersionedStore<[String: String]> {
        VersionedStore<[String: String]>(backing: .defaults(defaults, key: voiceMapKey),
                                         currentVersion: 1, log: speechLog)
    }

    public static func sessionVoiceList() -> [SessionVoice] {
        sessionVoiceStore.load() ?? []
    }

    public static func setSessionVoiceList(_ list: [SessionVoice]) {
        sessionVoiceStore.save(list) // logs on failure; a damaged blob is kept aside
    }

    /// Trimmed and case-folded, so "Baton", " baton " and "baton" are one project. Anything
    /// that normalises to nothing is not a label at all.
    public static func voiceKey(_ label: String) -> String {
        label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The voice a session speaks in: its own row if it has one, otherwise a voice from
    /// outside the list.
    ///
    /// The unlisted case is **stable**, not arbitrary. "Some other voice" chosen freshly each
    /// launch would make an unlisted project sound different every time, so the voice would
    /// say "not one of your named ones" instead of "this one again" — and the second is what
    /// makes it worth hearing at all. Derived from the name, so there is no state to keep.
    ///
    /// Returns nil when there is nothing to go on, and the category map decides instead.
    public static func assignedVoice(for session: String) -> String? {
        let key = voiceKey(session)
        guard !key.isEmpty else { return nil }

        let list = sessionVoiceList()
        if let match = list.first(where: { voiceKey($0.label) == key }),
           !match.voice.trimmingCharacters(in: .whitespaces).isEmpty {
            return match.voice
        }

        let taken = Set(list.map { $0.voice.lowercased() })
        let available = unlistedVoicePool.filter { !taken.contains($0.lowercased()) }
        guard !available.isEmpty else { return nil }
        return available[stableSlot(for: key, count: available.count)]
    }

    /// A stable bucket for a name, in `0 ..< count`.
    ///
    /// **The hash has to be our own.** Swift's `Hasher` is seeded randomly per process, so
    /// `"baton".hashValue` differs between launches: using it would have produced a voice that
    /// looked stable within one run and silently reshuffled on every restart. This is FNV-1a
    /// over the UTF-8 bytes, the same everywhere forever.
    ///
    /// **The fold before the modulo is not decoration.** A bare `hash % n` only ever looks at
    /// the low bits, and measured over twenty realistic names it never produced bucket 0 — one
    /// voice in the pool was unreachable and nothing would have reported it.
    static func stableSlot(for key: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        hash ^= hash >> 32
        return Int(hash % UInt64(count))
    }

    /// Carry anyone on the shipped 0.17.4 model over: its pins were a `[label: voice]` map,
    /// which is exactly a list with the order lost. Runs once; the old key is cleared so a
    /// later edit of the list is never overwritten by it.
    public static func migrateLegacySessionVoicesIfNeeded() {
        guard let legacy = defaults.dictionary(forKey: legacySessionVoicesKey) as? [String: String],
              !legacy.isEmpty
        else { return }
        var list = sessionVoiceList()
        let known = Set(list.map { voiceKey($0.label) })
        for (label, voice) in legacy.sorted(by: { $0.key < $1.key })
        where !known.contains(voiceKey(label)) {
            list.append(SessionVoice(label: label, voice: voice))
        }
        setSessionVoiceList(list)
        defaults.removeObject(forKey: legacySessionVoicesKey)
        defaults.removeObject(forKey: favouriteVoicesKey)
    }

    public static func voiceMap() -> [String: String] {
        if let map = voiceMapStore.load(), !map.isEmpty { return map }
        return defaultVoiceMap
    }

    public static func setVoiceMap(_ map: [String: String]) {
        voiceMapStore.save(map) // logs on failure; a damaged blob is kept aside
    }

    /// Restore the voice map and fallback toggle to their built-in defaults. Hosts are left
    /// alone — they're your servers, not a shippable default. Pass `includeHosts: true` to
    /// also clear them, which is "not set up".
    public static func resetToDefaults(includeHosts: Bool = false) {
        defaults.removeObject(forKey: voiceMapKey)
        defaults.removeObject(forKey: fallbackEnabledKey)
        defaults.removeObject(forKey: allowAutoPlayKey)
        defaults.removeObject(forKey: announceImmediatelyKey)
        defaults.removeObject(forKey: alertNotificationKey)
        defaults.removeObject(forKey: alertBannerKey)
        defaults.removeObject(forKey: transcriptionEnabledKey)
        defaults.removeObject(forKey: whisperModelKey)
        defaults.removeObject(forKey: bluetoothWarmupKey)
        defaults.removeObject(forKey: engineLingerKey)
        defaults.removeObject(forKey: favouriteVoicesKey)
        defaults.removeObject(forKey: legacySessionVoicesKey)
        defaults.removeObject(forKey: sessionVoicesKey)
        if includeHosts {
            defaults.removeObject(forKey: kokoroHostKey)
            defaults.removeObject(forKey: chatterboxHostKey)
            defaults.removeObject(forKey: whisperHostKey)
        }
    }

    // MARK: - Resolution
    /// Resolve a request to a concrete `Voice`.
    ///
    /// Precedence, most specific first:
    ///
    /// 1. An explicit `voice` argument. The agent asked for one by name; nothing overrides that.
    /// 2. The **session's** voice, so two agents running at once are told apart by ear rather
    ///    than by reading a name off a window. A pinned override first, else its stable slot
    ///    in the favourites pool (`assignedVoice(for:)`).
    /// 3. The `category` map, falling back to its "default" row.
    ///
    /// Session beats category deliberately, and it is the one ordering choice here worth
    /// arguing about. Category says what *kind* of thing is being said; session says *who* is
    /// saying it. With several agents running, two of them reporting a deploy is the case you
    /// most need to separate, and a category-wins order gives them the same voice at exactly
    /// that moment. An agent that genuinely wants a specific sound per message still has
    /// `voice`, which outranks both.
    ///
    /// An `engineOverride` (the tool's `engine` arg) then forces the engine regardless.
    public static func resolve(
        category: String?,
        explicitVoice: String?,
        engineOverride: Engine?,
        session: String? = nil
    ) -> Voice {
        if let explicitVoice, !explicitVoice.isEmpty {
            var v = parse(explicitVoice, fallbackEngine: engineOverride ?? .kokoro)
            if let engineOverride { v.engine = engineOverride }
            return v
        }
        if let session, let assigned = assignedVoice(for: session), !assigned.isEmpty {
            var v = parse(assigned, fallbackEngine: engineOverride ?? .kokoro)
            if let engineOverride { v.engine = engineOverride }
            return v
        }
        let map = voiceMap()
        // Case-insensitive category lookup so "Ops"/"OPS" resolve like "ops" instead of
        // silently falling through to "default".
        let key = (category?.isEmpty == false) ? category!.lowercased() : "default"
        let lowered = Dictionary(map.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        let spec = lowered[key] ?? lowered["default"] ?? "kokoro:af_heart"
        var v = parse(spec, fallbackEngine: .kokoro)
        if let engineOverride { v.engine = engineOverride }
        return v
    }

    /// Parse an `"engine:voice"` spec; a bare value uses `fallbackEngine`.
    private static func parse(_ spec: String, fallbackEngine: Engine) -> Voice {
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        if parts.count == 2, let engine = Engine(rawValue: parts[0].lowercased()) {
            return Voice(engine: engine, voice: parts[1])
        }
        return Voice(engine: fallbackEngine, voice: spec)
    }
}
