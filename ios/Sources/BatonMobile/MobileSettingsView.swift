import BatonDocuments
import BatonPlaybackKit
import BatonSubsonicKit
import SwiftUI

/// Minimal first-cut settings: the connected server, playback preferences that the
/// shared engine already persists, and the disconnect escape hatch.
struct MobileSettingsView: View {
    let model: MobileModel
    @Environment(\.nowPlayingPalette) private var wash
    @Environment(\.dismiss) private var dismiss
    @State private var showsDisconnectConfirm = false
    @State private var showsConnect = false
    /// Captured when the dialog opens so the copy can name what's about to go.
    @State private var purgePreview = SessionPurge.Preview(downloadCount: 0, downloadBytes: 0, historyCount: 0)
    /// Server credentials are revealed only behind a biometric challenge. Reset on every
    /// appearance of this screen, so unlocking once does not leave them visible for the
    /// life of the process.
    @State private var credentialsUnlocked = false
    @AppStorage(CrashReporting.enabledKey) private var sendsCrashReports = false
    /// Whether the reporter actually came up, re-read after each toggle.
    @State private var crashStatus = CrashReporting.currentStatus
    @AppStorage("baton.display.keepAwake") private var keepAwake = false
    /// Follow System unless the user has saved an appearance choice.
    @AppStorage(AppearanceSetting.key) private var appearanceRaw = AppearanceSetting.defaultValue.rawValue
    @AppStorage(LRCLIBLyrics.enabledKey) private var lrclibEnabled = false
    /// "Find More Like This", pointed outward at the public catalogues. Off by default.
    @AppStorage(ExternalDiscovery.enabledKey) private var externalDiscoveryEnabled = false
    @AppStorage(StreamQuality.wifiKey) private var wifiQuality = StreamQuality.original.rawValue
    /// Defaults to High rather than Original — the whole point is that the cellular case
    /// differs, and a default equal to Wi-Fi would make the setting a no-op for everyone
    /// who never opens this screen.
    @AppStorage(StreamQuality.cellularKey) private var cellularQuality = StreamQuality.high.rawValue
    @AppStorage(MobileModel.experimentalEngineKey) private var experimentalEngine = false
    /// Document clippings, on by default since an internal task. Read through `MobileDocuments` rather
    /// than `@AppStorage` so the switch and the feature agree on what an absent key means.
    @State private var documentsEnabled = MobileDocuments.isEnabled()
    /// Bumped after a cloud consent switch changes, so the switches re-read the ledger.
    @State private var consentRevision = 0
    @State private var showsWhatsNew = false
    /// A footer's "Learn more" opens Help at the topic it just requested.
    @State private var showsHelp = false
    /// In-app, not a Safari bounce — App Review's 5.1.1 wants the policy readable
    /// without leaving the app.
    @State private var showsPrivacyPolicy = false
    @State private var showsCrashConfirmation = false
    /// Whether the server is answering. Checked on appear, and on tap.
    /// Set when the Keychain refuses to hand over saved passwords, as opposed to holding none.
    /// Without it this screen shows an address and a username with no hint that the password
    /// behind them is simply unreachable.
    @State private var keychainFailure: Int32?

    @State private var serverStatus = ServerStatus()
    /// Whether the recognizer host is answering. Same rule: checked, never assumed.
    @State private var whisperStatus: ServiceStatus = .unknown

    /// Spells out everything the purge removes. Deleting someone's offline music quietly
    /// would be worse than not deleting it at all.
    /// Enough to recognise, not enough to copy. A fully hidden value is a screen that
    /// cannot answer "am I on the right server?" without a biometric prompt, which is
    /// worse than useless for the question people open Settings with.
    private static func masked(_ value: String) -> String {
        let visible = value.prefix(6)
        return value.count <= 6 ? "••••••" : "\(visible)••••••"
    }

    private var disconnectMessage: String {
        var parts = ["Baton will forget this music server and remove its data from this iPhone: listening history, playlisted downloads, radio bans, scrobble accounts, the music friend's key, and what the music friend remembers about you and has learned from your corrections. That also clears the friend's memory on your other devices the next time they sync."]
        if purgePreview.historyCount > 0 {
            parts.append("\(purgePreview.historyCount) plays will be cleared from this device. Your music server's own play counts are untouched.")
        }
        if purgePreview.downloadSummary != nil {
            parts.append("Deleting downloads cannot be undone.")
        }
        return parts.joined(separator: "\n\n")
    }

    /// "32 Hz" / "1.0 kHz" — a band label that stays narrow at every frequency.
    private func frequencyLabel(_ hz: Double) -> String {
        hz >= 1000 ? String(format: "%.0fk", hz / 1000) : String(format: "%.0f", hz)
    }

    /// Signed dB, so a boost and a cut are distinguishable at a glance.
    private func gainLabel(_ dB: Double) -> String {
        String(format: "%+.1f dB", dB)
    }

    /// Which external services are actually going to receive plays.
    private var scrobbleStatus: String {
        var on: [String] = []
        if model.listenBrainz.isEnabled { on.append("ListenBrainz") }
        if model.lastfm.isConnected { on.append("Last.fm") }
        return on.isEmpty ? "Server only" : on.joined(separator: ", ")
    }

    /// Ask the recognizer host whether it is there. `availableModels` is one GET and tries
    /// both routes, since WhisperX 404s the OpenAI model list while transcribing perfectly
    /// well — reporting that as unreachable would send someone off to debug their network.
    private func checkWhisper() async {
        let host = SpeechConfig.whisperBaseURL.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            whisperStatus = .notConfigured("No host yet")
            return
        }
        whisperStatus = .checking
        do {
            let models = try await TranscriptionService.availableModels()
            whisperStatus = .ok(
                detail: models.isEmpty ? "Connected, but it listed no models." : models.prefix(3).joined(separator: ", "),
                badge: models.isEmpty ? nil : "\(models.count)"
            )
        } catch let error as TranscriptionService.TranscribeError {
            whisperStatus = .unreachable(error.message)
        } catch {
            whisperStatus = .unreachable(ServiceStatus.describe(error))
        }
    }

    /// The phone half of the transcription setting. Without it the feature could never be
    /// switched on here, since the host lives in `UserDefaults` and there is nothing else on
    /// iOS that writes it.
    @ViewBuilder
    private var transcriptionSection: some View {
        Section("Transcription") {
            Toggle("Transcribe spoken tracks", isOn: Binding(
                get: { SpeechConfig.transcriptionEnabled },
                set: { SpeechConfig.transcriptionEnabled = $0 }
            ))
            LabeledContent("Whisper host") {
                HStack(spacing: 8) {
                    TextField("http://host:port", text: Binding(
                        get: { SpeechConfig.whisperBaseURL },
                        set: {
                            SpeechConfig.whisperBaseURL = $0.trimmingCharacters(in: .whitespaces)
                            // The tick belongs to the address that was checked, not the field.
                            whisperStatus = .unknown
                        }
                    ))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await checkWhisper() } }
                }
            }
            // Which model, and why the phone needs the field the Mac has always had.
            //
            // Without it this device asked every host for `whisper-1` — the OpenAI-compatible
            // default — while the Mac asked the same host for the large turbo model it was
            // configured with. A server that maps `whisper-1` onto whatever it loaded first
            // then answers the phone with a smaller model, and the same episode transcribes
            // visibly worse on iPhone than on the Mac for no reason anybody could see from
            // this screen.
            LabeledContent("Model") {
                TextField("whisper-1", text: Binding(
                    get: { SpeechConfig.whisperModel },
                    set: { SpeechConfig.whisperModel = $0.trimmingCharacters(in: .whitespaces) }
                ))
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            }
            // The phone had no way at all to find out whether the host it was pointed at
            // answers — the address just sat there, and the first sign of a wrong one was a
            // podcast that never transcribed. The status row lists what the host has, which
            // is also where the model name above is meant to come from.
            ServiceStatusRow(status: whisperStatus) { Task { await checkWhisper() } }
            SettingsFooter(
                text: "Reads a podcast episode back to you as text, with every line tappable to "
                    + "seek, and can summarize it into timestamped sections. The audio is uploaded "
                    + "to the server above, so it stays off until you set one. Songs work too, "
                    + "though how well depends almost entirely on the recognizer: WhisperX reads "
                    + "sung vocals, plain faster-whisper mostly does not.",
                topic: SettingsHelpTopic.transcription,
                onOpenHelp: { showsHelp = true }
            )
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let keychainFailure {
                    Section {
                        KeychainLockedBanner(status: keychainFailure)
                    }
                }
                Section {
                    if model.isDemoMode {
                        LabeledContent("Library", value: "Demo")
                        Button("Connect to Navidrome…") { showsConnect = true }
                    } else {
                        // First row in the section, because "is it working" is the question
                        // people open Settings with. The address and username below say
                        // what Baton was configured with; only this says whether any of it
                        // currently works.
                        ServiceStatusRow(status: serverStatus.state) {
                            Task { await serverStatus.check() }
                        }
                        // The comment above `credentialsUnlocked` has promised a biometric
                        // gate since this screen shipped, and the flag was declared and
                        // never read — so the address and username were simply on display
                        // to anyone holding an unlocked phone. `MusicFriendSettingsView`
                        // has done this properly for the agent's API key all along; this
                        // is the same pattern, finally applied where it was documented.
                        if credentialsUnlocked {
                            LabeledContent("Address", value: NavidromeConfig.serverURLString)
                            LabeledContent("User", value: NavidromeConfig.username)
                        } else {
                            LabeledContent("Address", value: Self.masked(NavidromeConfig.serverURLString))
                            LabeledContent("User", value: Self.masked(NavidromeConfig.username))
                            Button("Show Server Details") {
                                Task {
                                    credentialsUnlocked = await BiometricGate.authenticate(
                                        reason: "Show your music server address and username"
                                    )
                                }
                            }
                        }
                        Button("Disconnect…", role: .destructive) {
                            purgePreview = SessionPurge.preview(model)
                            showsDisconnectConfirm = true
                        }
                    }
                    // Reachable whether or not this phone is connected. It used to sit
                    // only in the connected branch, as a button that opened the Files
                    // picker — while the better route, scanning the Mac's code, was
                    // reachable only from first-run onboarding.
                    NavigationLink {
                        MacTransferView(model: model)
                    } label: {
                        Label("Set up from a Mac…", systemImage: "laptopcomputer.and.iphone")
                    }
                } header: {
                    Text("Music server")
                } footer: {
                    // Two servers, two names. This is the one that holds the library;
                    // the Baton server (books, shared place and settings) has its own Baton Server row below.
                    SettingsFooter(
                        text: (model.isDemoMode
                               ? "You're listening to the sample tracks built into Baton. "
                                 + "Connect your music server, such as Navidrome, to play your own library. "
                               : "Your music server holds your library. ")
                            + "Your Baton server, for books and keeping your devices in step, is set up under Baton Server below. Both can be the same machine.",
                        topic: SettingsHelpTopic.twoServers,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                // The Baton server on its own row, independent of the music friend: books, your
                // place in a book, shared settings and files for your Mac all use it, and the
                // friend's "Baton server" route reads the same fields (Lane B,
                // specs/self-hosted-services-gating.md).
                Section {
                    NavigationLink {
                        BatonServerSettingsView(config: model.agentConfig, model: model)
                    } label: {
                        LabeledContent {
                            Text(BatonServerSettingsView.summary(model.agentConfig)).foregroundStyle(.secondary)
                        } label: {
                            Label("Baton Server", systemImage: "server.rack")
                        }
                    }
                    .accessibilityIdentifier("settings-baton-server")
                } footer: {
                    SettingsFooter(
                        text: "Optional. A Baton server you run makes books, keeps your place and settings in step between devices, and carries files to your Mac. Until one is set up, nothing is sent anywhere.",
                        topic: SettingsHelpTopic.twoServers,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    NavigationLink {
                        MusicFriendSettingsView(config: model.agentConfig, model: model)
                    } label: {
                        LabeledContent {
                            if model.agentConfig.isReady {
                                Text("Ready").foregroundStyle(.green)
                            } else if model.agentConfig.isConfigured {
                                Text("Not tested").foregroundStyle(.secondary)
                            } else {
                                Text("Off").foregroundStyle(.secondary)
                            }
                        } label: {
                            Label("Music Friend", systemImage: "sparkles")
                        }
                    }
                } footer: {
                    Text(model.agentConfig.isReady
                         ? "The Friend tab is available."
                         : "Connect a model provider or your Baton server, then test it. The Friend tab appears once the test passes.")
                }

                // Alarm and Timer live where they are set now: the player's clock, any song, album,
                // playlist or book menu, and the pill above the player. Settings
                // keeps only whether the system may ring them.
                Section {
                    AlarmPermissionRow(alarms: model.alarms)
                } header: {
                    Text("Alarm and Timer")
                } footer: {
                    Text("Set an alarm or a timer from the clock in the player, from a song, album, playlist or book menu, or from the pill above the player.")
                }

                Section {
                    Toggle("Equalizer", isOn: Binding(
                        get: { model.equalizer.isEnabled },
                        set: { model.equalizer.isEnabled = $0 }
                    ))
                    if model.equalizer.isEnabled {
                        // Where it actually applies, right now, given the engine setting.
                        // Without this the ten bands below look like they affect whatever is
                        // playing, and for streamed music they do not.
                        Text(MusicEqualizer.scopeExplanation(
                            experimentalEngineEnabled: experimentalEngine))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if model.equalizer.isEnabled {
                        // Assigning `preset` only renamed the curve — the bands were left
                        // exactly as they were, so choosing "Rock" on the phone changed a
                        // label and nothing else. `apply` is what moves the sound, and it
                        // is what the Mac has always called.
                        Picker("Preset", selection: Binding(
                            get: { model.equalizer.preset },
                            set: { name in
                                // "Custom" is the label for a hand-tuned curve, not a
                                // preset you can apply. Selecting it means nothing.
                                guard name != "Custom" else { return }
                                model.equalizer.apply(preset: name)
                                model.preferenceSync.noteLocalChange("tonebox.music.eq.preset")
                                model.preferenceSync.noteLocalChange("tonebox.music.eq.gains")
                            }
                        )) {
                            // Without this the picker had no tag matching "Custom" and drew
                            // an empty row — which is how a hand-tuned EQ ended up looking
                            // like a broken screen.
                            if model.equalizer.preset == "Custom" {
                                Text("Custom").tag("Custom")
                            }
                            ForEach(MusicEqualizer.presets, id: \.name) { preset in
                                Text(preset.name).tag(preset.name)
                            }
                        }

                        // The Mac has had this since the EQ shipped; the phone could only
                        // get back to flat by dragging ten sliders and hoping.
                        Button("Flat / Reset", role: .destructive) {
                            model.equalizer.reset()
                            model.preferenceSync.noteLocalChange("tonebox.music.eq.preset")
                            model.preferenceSync.noteLocalChange("tonebox.music.eq.gains")
                        }
                    }

                    // The presets cover most listening; these are for the person who
                    // wants their own curve. Editing one renames the preset to whatever
                    // the resulting curve actually is — "Custom" for a shape no preset
                    // has, but "Flat" the moment every band is back at zero — because
                    // keeping the old name would misdescribe the sound.
                    if model.equalizer.isEnabled {
                        DisclosureGroup("Bands") {
                            ForEach(Array(MusicEqualizer.frequencies.enumerated()), id: \.offset) { index, hz in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(frequencyLabel(hz))
                                            .font(.caption.monospacedDigit())
                                            .frame(width: 52, alignment: .leading)
                                        Slider(
                                            value: Binding(
                                                get: { model.equalizer.gains.indices.contains(index) ? model.equalizer.gains[index] : 0 },
                                                set: {
                                                model.equalizer.setGain($0, band: index)
                                                model.preferenceSync.noteLocalChange("tonebox.music.eq.gains")
                                                // Editing a band can rename the curve —
                                                // back to flat is "Flat", not "Custom".
                                                model.preferenceSync.noteLocalChange("tonebox.music.eq.preset")
                                            }
                                            ),
                                            in: -12 ... 12,
                                            step: 0.5
                                        )
                                        Text(gainLabel(model.equalizer.gains.indices.contains(index) ? model.equalizer.gains[index] : 0))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(width: 48, alignment: .trailing)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("Equalizer")
                } footer: {
                    SettingsFooter(
                        text: """
                        Turns some frequencies up and others down: more bass, less \
                        harshness, whatever your headphones need. Start from a preset, or \
                        open Bands and move the sliders yourself. The preset name always \
                        describes the curve you actually have.
                        """,
                        topic: SettingsHelpTopic.equalizer,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    Toggle("Experimental audio engine", isOn: $experimentalEngine)
                        .accessibilityIdentifier("settings.experimentalEngine")
                        .onChange(of: experimentalEngine) { _, isOn in
                            // Without this the switch only took effect at the next launch,
                            // while the text below promised otherwise.
                            model.setExperimentalEngine(isOn)
                        }
                } header: {
                    Text("Advanced")
                } footer: {
                    Text("""
                    Plays music streamed from your music server through Baton's own audio \
                    pipeline instead of the system player. This is what makes the \
                    equalizer and the moving bars work on streamed music. On the \
                    standard player they only affect downloaded tracks. Podcasts, \
                    downloads and radio keep using the standard player. While it is on, \
                    gapless and crossfade are skipped, so track changes are plain cuts. \
                    It applies straight away, to whatever is playing.
                    """)
                }

                // The iPhone half of Stage 6. iOS has no per-app energy API, so
                // the comparable number is the app's own CPU time per second of audio —
                // the mechanism behind the cost, since the engine decodes in-process where
                // the system player hands the work off. Flip the switch above, play for the
                // same stretch each way, and read this.
                //
                // This whole section used to sit *inside* the `footer:` closure above, one
                // brace too deep. A `Section` inside a footer's ViewBuilder is silently
                // dropped, so `EngineCPUCostRow` shipped as dead code and the measurement it
                // exists for was never once on screen.
                Section("Engine cost") {
                    EngineCPUCostRow(model: model)
                }

                transcriptionSection

                // Books from Files, the share sheet or the + menu on Books. One switch:
                // off hides the import items and the book rows, and refuses "Open in Baton".
                Section {
                    Toggle("Documents", isOn: $documentsEnabled)
                        .onChange(of: documentsEnabled) { _, on in
                            BatonStorage.defaults.set(on, forKey: MobileDocuments.enabledKey)
                        }
                    // Where book audio lives, how big it is, and the cleanup rules (M6.4).
                    if documentsEnabled {
                        // No engine choice here, only what makes the books.
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Where books are made")
                            Text(MobileDocuments.whereBooksAreMade)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("settings-documents-voices")
                        Button {
                            HelpGuide.requestTopic(SettingsHelpTopic.voices)
                            showsHelp = true
                        } label: {
                            Label("Voices: on this Mac or on your Baton server", systemImage: "questionmark.circle")
                        }
                        .accessibilityIdentifier("settings-documents-voices-help")
                        NavigationLink {
                            MobileStorageView(model: model)
                        } label: {
                            Label("Storage", systemImage: "internaldrive")
                        }
                        .accessibilityIdentifier("settings-storage")
                        // What a cloud model may be sent for recaps (M4.6): the
                        // answer to the question Clippings asks, kept per provider.
                        ForEach(MobileRecap.cloudSources(model.agentConfig), id: \.consentID) { source in
                            Toggle(isOn: chapterConsent(source)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(ModelConsentWording.title(.chapter)) to \(ModelConsentWording.providerName(source))")
                                    Text(ModelConsentWording.whatIsSent(.chapter, to: source))
                                        .font(.footnote).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .accessibilityIdentifier("settings-cloud-chapters-\(source.provider.rawValue)")
                        }
                    }
                } header: {
                    Text("Documents")
                } footer: {
                    SettingsFooter(
                        text: "Turn documents into audiobooks from Books, Files or the share sheet.",
                        topic: SettingsHelpTopic.documents,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    Toggle("Gapless playback", isOn: Binding(
                        get: { model.music.gaplessEnabled },
                        set: { model.music.gaplessEnabled = $0 }
                    ))
                    if !model.music.gaplessEnabled {
                        Picker("Crossfade", selection: Binding(
                            get: { model.music.crossfadeSeconds },
                            set: { model.music.crossfadeSeconds = $0 }
                        )) {
                            Text("Off").tag(0.0)
                            ForEach([2.0, 4.0, 6.0, 8.0], id: \.self) { seconds in
                                Text("\(Int(seconds))s").tag(seconds)
                            }
                        }
                    }
                    Picker("Loudness", selection: Binding(
                        get: { model.music.loudnessMode },
                        set: { model.music.loudnessMode = $0 }
                    )) {
                        ForEach(StreamingPlaybackController.LoudnessMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    // Per-network stream quality. The server has always accepted a cap and
                    // nothing ever sent one, so a phone on cellular pulled the same bitrate
                    // as one on Wi-Fi.
                    // Off by default: both of these leave your own server, so each is a
                    // choice rather than an assumption. (There are two now — the comment
                    // here used to say "the one lookup", and said it for a while after it
                    // stopped being true.)
                    Toggle("Look Up Missing Lyrics", isOn: $lrclibEnabled)
                    // The master switch keeps its place; which sources it may ask, and the
                    // keys two of them need, live one level down — there was nowhere on the
                    // phone to enter those at all, so the results sheet asked for a key that
                    // could only be typed on a Mac.
                    NavigationLink {
                        MobileDiscoverySourcesView()
                    } label: {
                        LabeledContent("Look Outside My Library",
                                       value: externalDiscoveryEnabled ? "On" : "Off")
                    }
                    Picker("Appearance", selection: $appearanceRaw) {
                        ForEach(AppearanceSetting.allCases) { setting in
                            Text(setting.label).tag(setting.rawValue)
                        }
                    }
                    Picker("Wi-Fi Quality", selection: $wifiQuality) {
                        ForEach(StreamQuality.allCases) { quality in
                            Text(quality.label).tag(quality.rawValue)
                        }
                    }
                    Picker("Cellular Quality", selection: $cellularQuality) {
                        ForEach(StreamQuality.allCases) { quality in
                            Text(quality.label).tag(quality.rawValue)
                        }
                    }
                } header: {
                    Text("Sound")
                } footer: {
                    SettingsFooter(
                        text: """
                        Gapless plays an album with no silence between tracks, the way a \
                        live record was meant to run. Crossfade instead overlaps the end \
                        of one song with the start of the next. The two want opposite \
                        things, so crossfade is hidden while gapless is on. Loudness \
                        evens out volume between quiet and loud tracks so you stop \
                        reaching for the volume.

                        Look Up Missing Lyrics and Look Outside My Library are the two \
                        things here that talk to a service other than your own server. \
                        Lyrics sends a track's title, artist, album and length. Looking outside \
                        sends the artist and title of the track you asked about, so the \
                        public catalogues can say what else is out there, never your \
                        library or your history. Both are off until you turn them on.
                        """,
                        topic: SettingsHelpTopic.soundQuality,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    Toggle("Autoplay similar songs", isOn: Binding(
                        get: { model.music.autoplayEnabled },
                        set: { model.music.autoplayEnabled = $0 }
                    ))
                } header: {
                    Text("Queue")
                } footer: {
                    SettingsFooter(
                        text: """
                        When the queue runs out, Baton keeps playing with songs like the \
                        ones you just heard instead of falling silent. Turn it off if you \
                        want the music to stop where you told it to.
                        """,
                        topic: SettingsHelpTopic.queue,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    NavigationLink {
                        ScrobbleSettingsView(model: model)
                    } label: {
                        LabeledContent {
                            Text(scrobbleStatus).foregroundStyle(.secondary)
                        } label: {
                            Label("Scrobbling", systemImage: "waveform.badge.plus")
                        }
                    }
                } footer: {
                    Text("Send your plays to ListenBrainz and Last.fm. Your music server's own play counts need no setup.")
                }

                // Sharing: the share server this phone shares through (none until one is set,
                // specs/self-hosted-services-gating.md), and the songs it has shared, who
                // listened, and revoke or extend (docs/plan-song-sharing.md), as on the Mac.
                Section {
                    NavigationLink {
                        ShareServerSettingsView()
                    } label: {
                        LabeledContent {
                            Text(SongSharing.configuredServer()?.host ?? "Not set up").foregroundStyle(.secondary)
                        } label: {
                            Label("Share Server", systemImage: "server.rack")
                        }
                    }
                    .accessibilityIdentifier("settings-share-server")
                    NavigationLink {
                        SharedLinksView()
                    } label: {
                        LabeledContent {
                            let live = SongSharing.shared.ledger.records.filter { $0.isLive() }.count
                            Text(live == 0 ? "None" : "\(live) live").foregroundStyle(.secondary)
                        } label: {
                            Label("Shared Links", systemImage: "square.and.arrow.up")
                        }
                    }
                } header: {
                    Text("Sharing")
                } footer: {
                    SettingsFooter(
                        text: "Sharing a song with a friend outside your network needs a share server of your own. "
                            + "Shared Links lists what you've shared; each link is encrypted and ends on its own.",
                        topic: SettingsHelpTopic.shareServer,
                        onOpenHelp: { showsHelp = true }
                    )
                }

                Section {
                    Button { showsHelp = true } label: {
                        Label("Help & FAQ", systemImage: "questionmark.circle")
                    }
                    Button {
                        showsWhatsNew = true
                    } label: {
                        Label("What's New", systemImage: "sparkles")
                    }
                }

                Section {
                    Toggle("Send crash reports", isOn: Binding(
                        get: { sendsCrashReports },
                        set: { sendsCrashReports = $0; CrashReporting.apply(enabled: $0) }
                    ))
                    .accessibilityIdentifier("crash-reporting-toggle")
                    .disabled(!CrashReporting.isConfigured)
                    if CrashReporting.canTriggerTestCrash(
                        optedIn: sendsCrashReports,
                        configured: CrashReporting.isConfigured,
                        isInternalBuild: CrashReporting.isInternalTestFlightBuild
                    ) {
                        Button("Test crash reporting…", role: .destructive) {
                            showsCrashConfirmation = true
                        }
                    }
                } header: {
                    Text("Diagnostics")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if crashStatus == .unavailable {
                            Text(CrashReporting.unavailableMessage)
                        .accessibilityIdentifier("crash-reporting-unavailable")
                                .foregroundStyle(Color.warningTint)
                        }
                        Text(CrashReporting.isConfigured
                             ? "Off by default. Crash reports carry no server address, credentials or track names. The Subsonic auth parameters are stripped before anything is sent."
                             : "This build has no reporting endpoint compiled in, so nothing can be sent.")
                    }
                }
                .task(id: sendsCrashReports) {
                    crashStatus = await CrashReporting.settledStatus()
                }

                Section {
                    Toggle("Keep the screen awake", isOn: Binding(
                        get: { keepAwake },
                        set: { keepAwake = $0; UIApplication.shared.isIdleTimerDisabled = $0 }
                    ))
                } header: {
                    Text("Display")
                } footer: {
                    Text("""
                    Stops the screen locking while Baton is open, for a phone propped on \
                    a dock or a kitchen counter. Uses more battery, which is why it's off \
                    by default.
                    """)
                }

                Section {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                    Button { showsPrivacyPolicy = true } label: {
                        Label("Privacy Policy", systemImage: "hand.raised")
                    }
                } footer: {
                    Text("Baton is open source and MIT-licensed: the source is free forever; the App Store build funds development.")
                }
            }
            .nowPlayingWash(wash)
            // Settings is presented as a sheet from Home now, and it uses the pinned
            // header rather than a navigation bar — so without this there is nothing to
            // dismiss it with. Exactly the trap the keyboard fix just closed on two other
            // screens; adding a screen with no way out while fixing screens with no way
            // out would be its own kind of joke.
            .rootScreenHeader("Settings", subtitle: connectionLine) {
                Button("Done") { dismiss() }
                    .font(.body.weight(.semibold))
            }
            // Keyed, not bare. A plain `.task` runs once when the view first appears, so
            // connecting to a server from this very screen left the badge reading "Not
            // checked" — Settings was already on screen, so nothing re-ran. Keying on the
            // identity of the connection re-checks whenever it changes: a new server, a
            // different user, or leaving demo mode.
            .task(id: "\(model.isDemoMode)|\(NavidromeConfig.serverURLString)|\(NavidromeConfig.username)") {
                // Asked before the reachability probe, because an unreadable Keychain explains a
                // failure the probe would otherwise report as the server's fault. Account-
                // independent: a lock takes out every secret at once, demo mode included.
                keychainFailure = NavidromeKeychain.storeReadFailure()
                // Only when there is something to check — in demo mode there is no server,
                // and a red "can't reach" badge over the bundled library would be a lie.
                if !model.isDemoMode { await serverStatus.check() }
            }
            // The recognizer host is checked on the same terms as the music server: a saved
            // address that was never contacted is a setting, not a working feature.
            .task(id: SpeechConfig.whisperBaseURL) { await checkWhisper() }
            // Marked on dismissal however it was dismissed, the same as the automatic sheet
            // in `RootTabView` — a swipe closes a sheet just as much as the Done button does.
            .sheet(isPresented: $showsWhatsNew, onDismiss: { WhatsNewView.markShown() }) {
                WhatsNewView()
            }
            .sheet(isPresented: $showsHelp) { HelpView() }
            .sheet(isPresented: $showsPrivacyPolicy) {
                SafariView(url: URL(string: "https://batonmusic.app/privacy.html")!)
                    .ignoresSafeArea()
            }
            .confirmationDialog(
                "Crash Baton now?",
                isPresented: $showsCrashConfirmation,
                titleVisibility: .visible
            ) {
                Button("Crash and send report", role: .destructive) {
                    CrashReporting.triggerTestCrash()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Baton will close immediately. Reopen it afterward so the test report can finish sending to Crashbox.")
            }
            .confirmationDialog(
                "Disconnect from this music server?",
                isPresented: $showsDisconnectConfirm,
                titleVisibility: .visible
            ) {
                // Two buttons, because these are different intentions and only one of them
                // can't be undone. Naming the downloads in the button — not just the
                // message — means the irreversible choice can't be made by muscle memory.
                // Close Settings on the way out. Disconnecting sets `showsSetup`, but the
                // setup screen is a full-screen cover presented from the root — and it
                // cannot appear while this sheet is still up. Settings became a sheet when
                // it left the tab bar, and this went with it: you would disconnect and be
                // left looking at the settings of a server you no longer had.
                if let summary = purgePreview.downloadSummary {
                    Button("Disconnect and Delete \(summary)", role: .destructive) {
                        model.disconnect(keepDownloads: false)
                        dismiss()
                    }
                    Button("Disconnect, Keep Downloads") {
                        model.disconnect(keepDownloads: true)
                        dismiss()
                    }
                } else {
                    Button("Disconnect", role: .destructive) {
                        model.disconnect(keepDownloads: false)
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(disconnectMessage)
            }
            .sheet(isPresented: $showsConnect) {
                OnboardingView(onConnected: {
                    showsConnect = false
                    model.endDemo()
                    Task { await model.warmLibrary() }
                }, onCancel: {
                    showsConnect = false
                })
            }
        }
    }

    /// Which library you are actually looking at. The single most common question this
    /// screen answers, and it was three rows down inside a section.
    ///
    /// Host only, never the full URL: this line is on screen whenever Settings is, and a
    /// header is a poor place to park credentials or a private address.
    private var connectionLine: String? {
        if model.isDemoMode { return "Demo library" }
        let host = URL(string: NavidromeConfig.serverURLString)?.host
            ?? NavidromeConfig.serverURLString
        guard !host.isEmpty else { return nil }
        let user = NavidromeConfig.username
        return user.isEmpty ? host : "\(user) · \(host)"
    }

    /// A switch over the ledger the recap reads: on is "Always", off is "Not now".
    private func chapterConsent(_ source: ModelSource) -> Binding<Bool> {
        let ledger = ModelConsentLedger(defaults: BatonStorage.defaults)
        return Binding(
            get: { _ = consentRevision; return ledger.allows(source, .chapter) },
            set: { on in
                if on { ledger.grant(source, .chapter) } else { ledger.revoke(source, .chapter) }
                consentRevision += 1
            })
    }
}

/// Whether the system may ring Baton's alarms, with the way to change it.
private struct AlarmPermissionRow: View {
    let alarms: MobileAlarms
    @State private var permission: MobileAlarms.Permission?
    @Environment(\.openURL) private var openURL

    var body: some View {
        LabeledContent("Rings with Baton closed") {
            Text(text).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("settings-alarm-permission")
        .task { permission = await alarms.permission() }
        if permission == .notAsked {
            Button("Allow Alarms") {
                Task {
                    _ = await alarms.center.requestPermission()
                    permission = await alarms.permission()
                }
            }
        } else if permission == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
            Button("Turn On in iPhone Settings") { openURL(url) }
        }
    }

    private var text: String {
        switch permission {
        case .allowed?: "Allowed"
        case .notAsked?: "Not asked yet"
        case .denied?: "Off"
        case .unavailable?: "Only while Baton runs"
        case nil: ""
        }
    }
}
