import Foundation

/// Agent-native spoken task summaries — the `speak_summary` MCP tool. An agent finishes a
/// task and calls this with a short summary; Baton synthesizes it (Kokoro preset voices by
/// default, Chatterbox for a cloned/premium voice) and delivers it per `mode`: a macOS
/// notification with a Play button, an in-app banner with Play, or immediate playback — so a
/// spoken alert plays on your confirmation, in a voice chosen per task category.
///
/// Networking lives in `SpeechService`, playback + banner state in `SpeechPlaybackEngine`
/// (hung off `MusicModel` as `music.speech`), notifications in `SpeechNotifier`.
@MainActor
enum BatonMCPSpeakTools {
    /// Posts the "Task complete" notification. A seam so a test can see what would be posted
    /// without putting a real notification on the machine running the suite.
    static var postNotification: @MainActor (String, SpeechPlaybackEngine.Utterance) async -> SpeechNotifier.PostResult = {
        await SpeechNotifier.post(text: $0, utterance: $1)
    }

    // MARK: - Tool definition

    static func definition() -> [String: Any] {
        [
            "name": "speak_summary",
            "description": """
            Speak a short task-completion summary aloud through Baton. Put the summary in \
            `text`. Pick a voice by task `category` (mapped to a configured voice, e.g. \
            'ops', 'deploy', 'research', 'alert', or 'es' for Spanish; unknown categories \
            fall back to 'default'), or pass an explicit `voice`. `engine` selects Kokoro \
            (fast preset voices, default) or Chatterbox (premium / cloned voice). `mode` \
            controls delivery: 'notify' (the default, a macOS notification with a Play button), \
            'banner' (an in-app banner with Play), or 'auto' (speak immediately, no \
            confirmation). The user's Speech → Delivery settings may override this and route the \
            summary to one or more surfaces (speak now, notification, banner); the returned \
            `delivered` list reflects what actually happened. With no TTS server set up, Baton \
            speaks with the built-in macOS voice. If the self-hosted TTS server is \
            unreachable, Baton falls back to the built-in macOS voice (unless disabled in \
            Settings). Keep summaries short. \
            When several agents run at once, pass `session` with a short name for THIS agent \
            (e.g. the repo you're working in). Baton shows it above the transcript so the user \
            can see who is talking, and remembers it for the rest of this MCP connection. Send \
            it on your first call and later calls inherit it. It is never read aloud, so it \
            costs no listening time and does not need to be short enough to say. It also \
            picks the voice: the user maps agent names to voices in Settings, and anything \
            unmapped gets a distinct one, so agents are told apart by ear as well as on screen.
            """,
            "inputSchema": [
                "type": "object",
                "properties": [
                    "text": ["type": "string", "description": "The summary to speak. A sentence or two."],
                    "category": ["type": "string", "description": "Task category selecting a voice via the configured map (e.g. 'ops', 'deploy', 'research', 'alert', 'es'). Falls back to 'default'."],
                    "voice": ["type": "string", "description": "Explicit voice, overriding category. Either 'engine:voice' (e.g. 'kokoro:af_bella', 'chatterbox:Emily.wav') or a bare voice id."],
                    "engine": ["type": "string", "description": "'kokoro' (default, fast presets) or 'chatterbox' (premium / cloned voice)."],
                    "mode": ["type": "string", "description": "'notify' (default), 'banner', or 'auto'."],
                    "session": ["type": "string", "description": "Short name for the calling agent/session (e.g. 'global-services'). Never spoken: it labels the summary on screen and in history, and picks this agent's voice. Sticky for this MCP connection. Max 40 chars."],
                    "prepare": ["type": "string", "description": "Clean the text for the ear before speaking: 'terminal' (strip ANSI and shell prompts, keep the last command's output), 'browser' (drop web boilerplate), or 'generic'. Every option also removes anything shaped like a credential, shortens hashes and URLs, and announces code blocks rather than pronouncing them. Use 'terminal' when the text is command output."],
                ],
                "required": ["text"],
            ],
        ]
    }

    // MARK: - Handler

    static func run(
        _ args: [String: Any],
        _ music: MusicModel,
        sessionID: String? = nil
    ) async throws -> String {
        let text = try requireString(args, "text")
        guard text.count <= SpeechConfig.maxSummaryChars else {
            throw BatonMCPToolError(message: "Summary is too long (\(text.count) chars; max \(SpeechConfig.maxSummaryChars)). Keep it to a sentence or two.")
        }
        // Declare-then-resolve: an explicit `session` updates this connection's label,
        // otherwise we reuse whatever it declared earlier.
        //
        // The label on *this* call wins outright, and that ordering is the whole fix for
        // stateless clients. Stickiness is keyed by the MCP session id the server mints at
        // `initialize`, so a client that posts a bare `tools/call` — which is exactly what
        // the bundled `baton-say` does — has no id, and both `declare` and `label` drop the
        // name on the floor. Its `session` argument was accepted and silently discarded.
        // Remembering a label needs a connection to remember it against; honouring one
        // handed over in the call does not.
        music.speechLabels.declare(optionalString(args, "session"), forSession: sessionID)
        let sessionLabel = SpeechSessionLabels.normalize(optionalString(args, "session"))
            ?? music.speechLabels.label(forSession: sessionID)
        let category = optionalString(args, "category")
        let explicitVoice = optionalString(args, "voice")
        let engineOverride = optionalString(args, "engine")
            .flatMap { SpeechConfig.Engine(rawValue: $0.lowercased()) }
        let requestedMode = (optionalString(args, "mode") ?? "notify").lowercased()
        guard ["auto", "banner", "notify"].contains(requestedMode) else {
            throw BatonMCPToolError(message: "Unknown mode \"\(requestedMode)\". Use 'notify', 'banner', or 'auto'.")
        }
        // The user's Settings → Speech → Delivery decides the concrete surfaces. When they defer
        // to the agent, the requested `mode` is honored (with the SEC-12 auto-play gate on an
        // agent's `auto`, so a leaked token can't blast audio); otherwise their own surfaces
        // compose — speak-now and/or notification and/or banner.
        let plan = SpeechConfig.deliveryPlan(
            announceImmediately: SpeechConfig.announceImmediately,
            allowAgentAutoPlay: SpeechConfig.allowAutoPlay,
            notification: SpeechConfig.alertWithNotification,
            banner: SpeechConfig.alertWithBanner,
            requestedMode: requestedMode
        )

        let voice = SpeechConfig.resolve(
            category: category, explicitVoice: explicitVoice, engineOverride: engineOverride,
            session: sessionLabel
        )

        // Try the self-hosted server; if it's unreachable and fallback is on, speak the text
        // with the built-in macOS voice so a summary is never silently dropped. With no server
        // stored, `SpeechService` sends nothing and the built-in voice speaks it.
        // What gets synthesized is the summary and nothing else. The session name is *shown*
        // above the transcript (`sessionLabel` below), never spoken: it was a prefix on the
        // synthesized text until the HUD could display it, and reading a name aloud before a
        // sentence costs listening time on every speaker change to say what a glance says free.
        // Optional cleaning, for callers handing over text scraped off a screen rather than an
        // authored summary — the `baton-say` CLI, chiefly. Reuses the read-aloud pipeline rather
        // than growing a second redactor: a shell script cannot be trusted to strip a token, and
        // two implementations of that would drift.
        let prepared: String
        if let profileName = optionalString(args, "prepare") {
            guard let profile = SpeakableText.SourceProfile(rawValue: profileName.lowercased()) else {
                throw BatonMCPToolError(message: "Unknown prepare \"\(profileName)\". Use 'terminal', 'browser', or 'generic'.")
            }
            let chunks = SpeakableText.prepare(text, profile: profile)
            guard !chunks.isEmpty else {
                throw BatonMCPToolError(message: "Nothing speakable was left after cleaning that text.")
            }
            prepared = chunks.joined(separator: " ")
        } else {
            prepared = text
        }
        let spokenText = prepared
        let utterance: SpeechPlaybackEngine.Utterance
        var engineUsed = voice.engine.rawValue
        do {
            let audio = try await SpeechService.synthesize(text: spokenText, voice: voice)
            utterance = .file(try writeTemp(audio))
        } catch let error as SpeechService.SynthError where error.isNotSetUp {
            // No server stored for this engine: nothing was sent, and the system voice is the
            // voice, whatever the fallback switch says (O3).
            utterance = .native(spokenText)
            engineUsed = "system"
        } catch let error as SpeechService.SynthError {
            guard SpeechConfig.fallbackEnabled else { throw BatonMCPToolError(message: error.message) }
            utterance = .native(spokenText)
            engineUsed = "system (fallback)"
            // The reason, not a guess at it. "Host unreachable" is equally true of a sleeping
            // server and of a refused Local Network grant, and those want opposite responses
            // `SynthError` already distinguishes them, so log what it said.
            speechLog.notice("falling back to the system voice: \(error.message, privacy: .public)")
        } catch {
            throw BatonMCPToolError(message: error.localizedDescription)
        }

        // Record every spoken summary so any past one can be replayed later, keeping the resolved
        // voice ("engine:voice", or nil when the system-voice fallback was used) so Replay reproduces
        // the same sound.
        let usedFallback = engineUsed.hasPrefix("system")
        // `prepared`, never the raw `text`. When a caller asks for cleaning, the raw text is
        // screen scrapings that may carry a credential — and this store persists to disk. A
        // redactor that protects the speaker but writes the secret to UserDefaults protects
        // nothing. Found by driving the real app; no unit test covered the history write here.
        music.nowPlayingSummaryID = music.speechHistory.record(
            text: prepared,
            voice: usedFallback ? nil : "\(voice.engine.rawValue):\(voice.voice)",
            engine: usedFallback ? "system" : voice.engine.rawValue,
            category: category,
            sessionLabel: sessionLabel
        )

        // Execute every surface the plan calls for — they compose, so a summary can be spoken
        // now AND leave a notification, or wait as both a banner and a notification.
        var delivered: [String] = []
        var bannerShown = false
        if plan.speakNow {
            music.speech.play(utterance, text: spokenText, sessionLabel: sessionLabel)
            delivered.append("speaking")
        }
        // A banner asks "shall I play this?". There is nothing to ask once it has already been
        // spoken, so a summary delivered to both surfaces does not also queue one.
        //
        // This overlap was always odd and was papered over rather than resolved: `confirmBanner`
        // carries a workaround for it, because the immediate play consumes and deletes the temp
        // clip, leaving the banner's own Play to do nothing. Harmless while banners were a single
        // slot that overwrote itself; once they became a queue, every spoken summary left behind
        // an unanswerable banner and they piled up with no way to drain.
        if plan.banner, !plan.speakNow {
            music.speech.presentBanner(text: spokenText, utterance: utterance, sessionLabel: sessionLabel)
            bannerShown = true
            delivered.append("banner_shown")
        }
        var fallback: String?
        if plan.notify {
            // If notifications are denied/undelivered, fall back to an in-app banner and say so —
            // never report "notified" for a summary the user will never see.
            switch await postNotification(spokenText, utterance) {
            case .delivered:
                delivered.append("notified")
            case .denied:
                fallback = "notifications-denied"
                if !bannerShown {
                    music.speech.presentBanner(text: spokenText, utterance: utterance, sessionLabel: sessionLabel)
                    bannerShown = true
                    delivered.append("banner_shown")
                }
            }
        }
        return status(delivered: delivered, engine: engineUsed, voice: voice, text: text, fallback: fallback)
    }

    // MARK: - Helpers

    /// Directory holding staged speech clips.
    static var tempDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("baton-speech", isDirectory: true)
    }

    /// Delete staged clips older than a day. Call at launch so orphaned WAVs (a summary that
    /// was never played/dismissed) don't accumulate. Played clips are deleted immediately by
    /// the playback engine.
    static func sweepStaleTempFiles(olderThan seconds: TimeInterval = 86_400, now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: tempDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for url in files {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > seconds {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Write synthesized audio to a temp file so a later confirmation (banner tap / notification
    /// Play action) can play it instantly without re-synthesizing.
    ///
    /// Internal rather than private because read-aloud stages its chunks the same way, and a
    /// second staging directory would need a second launch-time sweep to keep it from filling
    /// up. One directory, one `sweepStaleTempFiles`.
    static func writeTemp(_ data: Data) throws -> URL {
        let dir = tempDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).wav")
        do { try data.write(to: url) } catch {
            throw BatonMCPToolError(message: "Couldn't stage speech audio: \(error.localizedDescription)")
        }
        return url
    }

    private static func status(delivered: [String], engine: String, voice: SpeechConfig.Voice, text: String, fallback: String? = nil) -> String {
        var payload: [String: Any] = [
            // `status` is the primary surface (first action taken); `delivered` is the full set,
            // since a summary can reach the user through more than one surface at once.
            "status": delivered.first ?? "queued",
            "delivered": delivered,
            "engine": engine,
            "voice": voice.voice,
            "chars": text.count,
        ]
        if let fallback { payload["fallback"] = fallback }
        return BatonMCPToolCatalog.jsonText(payload)
    }

    private static func requireString(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = args[key] as? String, !value.isEmpty else {
            throw BatonMCPToolError(message: "Missing required argument '\(key)'.")
        }
        return value
    }

    private static func optionalString(_ args: [String: Any], _ key: String) -> String? {
        guard let value = args[key] as? String, !value.isEmpty else { return nil }
        return value
    }
}
