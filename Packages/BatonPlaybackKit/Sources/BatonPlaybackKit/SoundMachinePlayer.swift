import Foundation

/// Where the Sound Machine's sound comes from: `SoundMachineEngine` in the apps, a recorder in
/// the tests. The player says what to play and how loud; the output owns the audio, including
/// a layer's own two-second fade as it comes, goes or changes sound.
@MainActor
public protocol SoundMachineOutput: AnyObject {
    /// The sounds this build can play: the noises always, a recording when its loop is bundled.
    var availableSounds: Set<SoundMachineSound> { get }
    func start() throws
    func stop()
    /// The layers as they should be now. New ones fade in, missing ones fade out, a layer whose
    /// sound changed crossfades, and volume and Tone follow.
    func apply(layers: [SoundMachineLayer])
    /// The overall level, 0 to 1: master volume times the envelope.
    func setMasterGain(_ gain: Double)
    /// Where the person's own sounds' files are. The player sets it once the
    /// output exists; an output that plays none of them can leave it alone.
    func setCustomSoundFiles(_ resolve: @escaping @MainActor (UUID) -> URL?)
}

public extension SoundMachineOutput {
    func setCustomSoundFiles(_ resolve: @escaping @MainActor (UUID) -> URL?) {}
}

/// An output with something to release when it is dropped.
@MainActor
public protocol SoundMachineShutdown: AnyObject {
    func shutdown()
}

/// Runs the Sound Machine: what plays, until when, and how loud, independent
/// of the music queue, so skip, shuffle, history and the music sleep timer leave it alone.
///
/// The end is worked out on every tick, not scheduled once: the rule's end, the next Baton
/// alarm or timer (it always gives way to one, spec "With an alarm"), and a stop the person
/// asked for, whichever is soonest. An alarm moved, switched off or added while it plays is
/// therefore just the next tick's answer.
@MainActor
@Observable
public final class SoundMachinePlayer {
    public let store: SoundMachineStore

    public private(set) var isPlaying = false
    /// The layers playing now, or the ones the sheet is about to start.
    public private(set) var layers: [SoundMachineLayer]
    public private(set) var masterVolume: Double
    public private(set) var rule: SoundMachineEndRule
    /// The saved mix playing, while its layers are unchanged.
    public private(set) var mixName: String?
    /// When the machine will stop, all things considered; nil plays on.
    public private(set) var endsAt: Date?
    /// When this run started, for Now Playing's elapsed time.
    public private(set) var startedAt: Date?
    /// "Until my alarm" lost its alarm and now ends an hour on (the pill says so).
    public private(set) var alarmFellAway = false
    /// The last thing that went wrong starting, for the sheet.
    public private(set) var problem: String?

    @ObservationIgnored public var output: SoundMachineOutput?
    /// Makes the output on the first start, so nothing touches audio at launch.
    @ObservationIgnored public var makeOutput: (@MainActor () throws -> SoundMachineOutput)?
    /// What this build can play before the output exists: the generated sounds, and the
    /// recording-only ones whose loop is bundled. Setting it drops from the sheet a remembered
    /// layer this build cannot play. The store still has it until the next start or edit saves
    /// the layers that play, which leave it out.
    @ObservationIgnored public var bundledSounds: Set<SoundMachineSound> = SoundMachineSound.generated {
        didSet {
            guard !isPlaying else { return }
            let playable = SoundMachinePlan.playable(layers, available: availableSounds, custom: store.customIDs)
            if playable != layers { layers = playable }
        }
    }
    /// The next Baton alarm after the given moment (alarms only), for "Until my alarm".
    @ObservationIgnored public var nextAlarm: @MainActor (Date) -> Date? = { _ in nil }
    /// The next Baton alarm or timer after the given moment, which the machine fades out for.
    @ObservationIgnored public var nextAlarmOrTimer: @MainActor (Date) -> Date? = { _ in nil }
    /// Called before the output starts: the iPhone activates its audio session here.
    @ObservationIgnored public var willStart: (@MainActor () -> Void)?
    /// Called after every start and stop: the iPhone's Now Playing follows it.
    @ObservationIgnored public var didChange: (@MainActor () -> Void)?
    @ObservationIgnored public var now: () -> Date = Date.init
    @ObservationIgnored public var calendar: () -> Calendar = { Calendar.autoupdatingCurrent }

    @ObservationIgnored private var envelope: SoundMachineEnvelope?
    /// The rule's own end for this run, fixed at the start (or at the hour fallback).
    @ObservationIgnored private var ruleEnd: Date?
    @ObservationIgnored private var stopRequestedAt: Date?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var rememberTask: Task<Void, Never>?

    #if !os(watchOS)
    /// Adding one of the person's own sounds: the file or link, the preview, the save.
    public let importer: SoundMachineImporter
    #endif

    public init(store: SoundMachineStore) {
        self.store = store
        layers = store.layers
        masterVolume = store.masterVolume
        rule = store.rule
        #if !os(watchOS)
        importer = SoundMachineImporter(store: store)
        #endif
    }

    public var availableSounds: Set<SoundMachineSound> {
        output?.availableSounds ?? bundledSounds
    }

    public var title: String { SoundMachinePlan.title(layers, mixName: mixName, names: names) }

    /// The person's sounds' names, and the name of one deleted while it fades out, so the pill
    /// and Now Playing do not change to the fallback during the fade.
    private var names: [UUID: String] { store.customNames.merging(fadingNames) { kept, _ in kept } }
    /// See `names`; emptied when the run finishes.
    private var fadingNames: [UUID: String] = [:]

    /// Whether this build and this device can play `source`: a built-in sound this build has, or
    /// one of the person's sounds still in the store.
    public func canPlay(_ source: SoundMachineSource) -> Bool {
        switch source {
        case .builtIn(let sound): return availableSounds.contains(sound)
        case .custom(let id): return store.customSound(id: id) != nil
        }
    }

    /// A sound's name: the built-in title, or the person's own.
    public func name(of source: SoundMachineSource) -> String {
        SoundMachinePlan.name(of: source, names: names)
    }

    /// A choice's name, the person's own for one of theirs.
    public func title(of choice: SoundMachineChoice) -> String {
        if case .custom(let id) = choice { return name(of: .custom(id)) }
        return choice.title
    }

    /// The first of the person's sounds in what plays or is chosen, for the Your Sounds row.
    public var customSoundInMix: SoundMachineCustomSound? {
        for layer in layers {
            if case .custom(let id) = layer.source, let sound = store.customSound(id: id) { return sound }
        }
        return nil
    }

    /// The pill's text.
    public func pillText(at date: Date) -> String {
        "\(title) · \(SoundMachinePlan.remaining(until: endsAt, now: date, calendar: calendar()))"
    }

    // MARK: Starting and stopping

    /// Starts with what it remembers: one tap from a menu.
    public func startRemembered() {
        start(layers: store.layers, rule: store.rule, mixName: mixName)
    }

    /// Plays a saved mix, leaving out what this build cannot play. A mix with nothing this build
    /// can play starts nothing: false, and `problem` says why.
    @discardableResult
    public func start(mix: SoundMachineMix, rule: SoundMachineEndRule? = nil) -> Bool {
        guard canPlay(mix) else {
            problem = Self.unavailableMessage(for: mix)
            return false
        }
        start(layers: mix.layers, rule: rule ?? store.rule, mixName: mix.name)
        return problem == nil
    }

    /// Plays `sound` alone. A sound this build cannot play (a recording-only one without its
    /// loop) starts nothing, not another sound in its place: false, and `problem` says why.
    @discardableResult
    public func start(sound: SoundMachineSound, rule: SoundMachineEndRule? = nil) -> Bool {
        start(source: .builtIn(sound), rule: rule)
    }

    /// Plays `source` alone: a built-in sound, or one of the person's.
    @discardableResult
    public func start(source: SoundMachineSource, rule: SoundMachineEndRule? = nil) -> Bool {
        guard canPlay(source) else {
            problem = Self.unavailableMessage(for: source)
            return false
        }
        let tone = layers.first(where: { $0.source == source })?.tone ?? store.tone(for: source)
        if let sound = source.sound, sound.isNoiseColor { store.remember(noiseColor: sound) }
        start(layers: [SoundMachineLayer(source: source, volume: 1, tone: tone)], rule: rule ?? store.rule, mixName: nil)
        return problem == nil
    }

    /// A menu's entry: Noise starts the colour last used.
    @discardableResult
    public func start(choice: SoundMachineChoice, rule: SoundMachineEndRule? = nil) -> Bool {
        start(source: source(for: choice), rule: rule)
    }

    /// Whether this build can play any of `mix`; the menus leave out one it cannot.
    public func canPlay(_ mix: SoundMachineMix) -> Bool {
        mix.layers.contains { canPlay($0.source) }
    }

    static func unavailableMessage(for source: SoundMachineSource) -> String {
        switch source {
        case .builtIn(let sound): return sound.unavailableMessage
        case .custom: return "That sound is no longer in Your Sounds."
        }
    }

    static func unavailableMessage(for mix: SoundMachineMix) -> String {
        "None of the sounds in \(mix.name) are in this version of Baton."
    }

    /// Starts `layers` for `rule`, or replaces what plays with them (crossfading, the duration
    /// starting again).
    public func start(layers requested: [SoundMachineLayer], rule: SoundMachineEndRule, mixName: String? = nil) {
        if output == nil, let makeOutput {
            do {
                let made = try makeOutput()
                made.setCustomSoundFiles { [weak store] id in store?.fileURL(for: id) }
                output = made
            } catch {
                problem = "The Sound Machine could not start: \(error.localizedDescription)"
                return
            }
        }
        guard let output else {
            problem = "The Sound Machine is not ready yet."
            return
        }
        let playable = SoundMachinePlan.playable(requested, available: output.availableSounds, custom: store.customIDs)
        layers = playable
        fadingNames = [:]
        self.rule = effective(rule)
        self.mixName = mixName
        problem = nil
        store.remember(layers: playable)
        store.remember(rule: rule)
        let start = now()
        // The level the run being replaced is at now, against the end it was keeping to.
        var replaced = isPlaying ? envelope : nil
        let replacedLevel = replaced?.level(at: start, end: endsAt)
        ruleEnd = self.rule.end(from: start, nextAlarm: nextAlarm(start), calendar: calendar())
        alarmFellAway = false
        stopRequestedAt = nil
        // A new run: the last run's end does not stop this one (see `tick`).
        endsAt = nil
        let wasPlaying = isPlaying
        if !wasPlaying {
            willStart?()
            do {
                try output.start()
            } catch {
                problem = "The Sound Machine could not start: \(error.localizedDescription)"
                return
            }
            output.setMasterGain(0)
        }
        // Held by a call: the layers go to the output when it resumes (`resumeAfterSuspension`),
        // not to an engine that is stopped.
        if !suspended { output.apply(layers: playable) }
        // Replacing what plays starts from the level it was at and lets each layer's own
        // two-second fade do the change: at full it stays at full, part-way through a fade it
        // rises to full over two seconds. Only a machine starting from silence fades in.
        envelope = SoundMachineEnvelope(startedAt: start, plannedEnd: currentEnd(at: start), replacingAt: replacedLevel)
        startedAt = start
        isPlaying = true
        tick()
        startTicking()
        didChange?()
    }

    /// ✕ and Stop: a two-second fade, then silence.
    public func stop() {
        guard isPlaying else { return }
        stopRequestedAt = now().addingTimeInterval(SoundMachinePlan.quickFade)
        tick()
    }

    /// Stops at once, no fade: the Mac going to sleep, the app quitting.
    public func stopNow() {
        guard isPlaying else { return }
        finish()
    }

    private func finish() {
        tickTask?.cancel()
        tickTask = nil
        output?.setMasterGain(0)
        output?.stop()
        isPlaying = false
        suspended = false
        envelope = nil
        endsAt = nil
        startedAt = nil
        ruleEnd = nil
        stopRequestedAt = nil
        alarmFellAway = false
        if !fadingNames.isEmpty {
            // One of the person's sounds was deleted as it played: next time is the fallback.
            fadingNames = [:]
            layers = SoundMachinePlan.playable(layers, available: availableSounds, custom: store.customIDs)
            mixName = nil
        }
        didChange?()
    }

    // MARK: Interruptions

    /// A call or Siri took the audio: hold the run where it is.
    public func suspend() {
        guard isPlaying, !suspended else { return }
        suspended = true
        output?.stop()
    }

    /// The interruption ended: carry on, unless the run's end passed meanwhile.
    public func resumeAfterSuspension() {
        guard isPlaying, suspended else { return }
        suspended = false
        // The end already found counts first, as in `tick`: an alarm passed during the call
        // makes "the next alarm" tomorrow's. A run that is over ends here, without waking the
        // audio session or the output.
        let date = now()
        if let reached = endsAt, date >= reached {
            finish()
            return
        }
        if let end = currentEnd(at: date), end <= date {
            finish()
            return
        }
        do {
            willStart?()
            try output?.start()
            output?.apply(layers: layers)
            tick()
        } catch {
            problem = "The Sound Machine could not resume: \(error.localizedDescription)"
            finish()
        }
    }

    /// The output is gone (the audio server reset): stop, and make a new one on the next start.
    public func discardOutput() {
        stopNow()
        if let engine = output as? SoundMachineShutdown { engine.shutdown() }
        output = nil
    }

    /// The output had to rebuild (a device change, media services reset): give it the layers
    /// and level again.
    public func outputDidRestart() {
        guard isPlaying, !suspended else { return }
        output?.apply(layers: layers)
        tick()
    }

    // MARK: Changing the mix

    /// The colour the Noise tile plays: the last used, Pink at first.
    public var noiseColor: SoundMachineSound { store.noiseColor }

    /// The sound a choice plays: Noise is the colour last used.
    public func source(for choice: SoundMachineChoice) -> SoundMachineSource {
        switch choice {
        case .noise: return .builtIn(noiseColor)
        case .sound(let sound): return .builtIn(sound)
        case .custom(let id): return .custom(id)
        }
    }

    /// The person's own sounds as choices, in the order added.
    public var customChoices: [SoundMachineChoice] {
        store.customSounds.map { .custom($0.id) }
    }

    /// Every choice: the built-in ones this build has, then the person's own. The grid shows
    /// only the built-in ones; the swap menus and Add to Mix offer all.
    public var allChoices: [SoundMachineChoice] {
        SoundMachineChoice.all(available: availableSounds) + customChoices
    }

    /// Adds a layer of `sound`, if there is room and it is not already in.
    public func addLayer(_ sound: SoundMachineSound) {
        addLayer(source: .builtIn(sound))
    }

    /// Adds a layer of `source`, if there is room, it is not already in and it can play.
    public func addLayer(source: SoundMachineSource) {
        guard layers.count < SoundMachinePlan.maxLayers, !layers.contains(where: { $0.source == source }),
              canPlay(source) else { return }
        if let sound = source.sound, sound.isNoiseColor { store.remember(noiseColor: sound) }
        edit { $0.append(SoundMachineLayer(source: source, tone: store.tone(for: source))) }
    }

    /// Add to Mix: Noise joins once, in the colour last used.
    public func addLayer(_ choice: SoundMachineChoice) {
        guard !layers.contains(where: { choice.contains($0.source) }) else { return }
        addLayer(source: source(for: choice))
    }

    /// What Add to Mix offers: the choices not in the mix yet, none once it has four.
    public var choicesToAdd: [SoundMachineChoice] {
        guard layers.count < SoundMachinePlan.maxLayers else { return [] }
        return allChoices.filter { choice in !layers.contains { choice.contains($0.source) } }
    }

    /// The sheet's tile (owner: "Tap switches"): plays `sound` alone instead
    /// of what plays. While playing it takes over a layer already there, so the engine
    /// crossfades it and the time left stays; a mix becomes that one sound, at full volume as
    /// `start(sound:)` plays one sound (a layer's mix level is no level for it alone). With
    /// nothing playing it is the sound Start plays. The sound alone already is a no-op.
    public func choose(_ sound: SoundMachineSound) {
        choose(SoundMachineSource.builtIn(sound))
    }

    /// The same for any sound, the person's own included: their list follows the tiles' rule.
    public func choose(_ source: SoundMachineSource) {
        guard canPlay(source) else { return }
        if layers.count == 1, layers[0].source == source { return }
        if let sound = source.sound, sound.isNoiseColor { store.remember(noiseColor: sound) }
        // The Tone each sound has now is the one it comes back with.
        store.remember(layers: layers)
        let tone = store.tone(for: source)
        let wasMix = layers.count > 1
        edit { layers in
            var layer: SoundMachineLayer
            if let kept = layers.first(where: { $0.source == source }) {
                layer = kept
            } else {
                layer = layers.first ?? SoundMachineLayer(source: source)
                layer.source = source
                layer.tone = tone
            }
            if wasMix { layer.volume = 1 }
            layers = [layer]
        }
    }

    /// The tile for a choice. Noise while a noise colour plays alone, or is in the mix, keeps
    /// that colour; otherwise it is the colour last used.
    public func choose(_ choice: SoundMachineChoice) {
        if let playing = layers.first(where: { choice.contains($0.source) }) {
            choose(playing.source)
        } else {
            choose(source(for: choice))
        }
    }

    /// The noise layer's White / Pink / Brown: a swap, crossfading, remembered for the tile.
    public func setNoiseColor(_ color: SoundMachineSound, layer id: UUID) {
        guard color.isNoiseColor, let layer = layers.first(where: { $0.id == id }), layer.source.isNoiseColor,
              layer.sound != color else { return }
        swap(layer: id, to: color)
        if layers.contains(where: { $0.id == id && $0.sound == color }) { store.remember(noiseColor: color) }
    }

    public func removeLayer(id: UUID) {
        guard layers.count > 1 || !isPlaying else {
            // Taking the last layer away while it plays is a stop.
            stop()
            return
        }
        edit { $0.removeAll { $0.id == id } }
    }

    /// A layer takes another sound, crossfading; the time left and its volume stay, and it
    /// takes the new sound's own Tone, so each sound keeps its own.
    public func swap(layer id: UUID, to sound: SoundMachineSound) {
        swap(layer: id, to: SoundMachineSource.builtIn(sound))
    }

    public func swap(layer id: UUID, to source: SoundMachineSource) {
        guard canPlay(source), !layers.contains(where: { $0.source == source && $0.id != id }),
              layers.contains(where: { $0.id == id && $0.source != source }) else { return }
        // The Tone the old sound has now is the one it comes back with.
        store.remember(layers: layers)
        let tone = store.tone(for: source)
        edit { layers in
            guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
            layers[index].source = source
            layers[index].tone = tone
        }
    }

    /// The layer's swap menu: Noise takes the colour last used.
    public func swap(layer id: UUID, to choice: SoundMachineChoice) {
        guard let layer = layers.first(where: { $0.id == id }), !choice.contains(layer.source) else { return }
        swap(layer: id, to: source(for: choice))
    }

    /// Deletes one of the person's sounds: from the store, its saved mixes, and
    /// what plays. The last layer going while it plays is a stop, as removing a layer is.
    public func deleteCustomSound(id: UUID) {
        let source = SoundMachineSource.custom(id)
        let layer = layers.first { $0.source == source }
        let name = store.customSound(id: id)?.name
        store.deleteCustomSound(id: id)
        guard let layer else { return }
        if isPlaying, layers.count > 1 {
            edit { $0.removeAll { $0.id == layer.id } }
            return
        }
        guard isPlaying else {
            layers = SoundMachinePlan.playable(layers, available: availableSounds, custom: store.customIDs)
            mixName = nil
            return
        }
        // Alone, it fades out under its own name (the open file plays on until then); `finish`
        // then leaves the store's fallback for next time. A slider save still pending cannot
        // write it back: the store leaves out a sound no longer in its list.
        if let name { fadingNames[id] = name }
        stop()
    }

    public func setVolume(_ volume: Double, layer id: UUID) {
        edit(clearsMix: false, isDrag: true) { layers in
            guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
            layers[index].volume = min(max(volume, 0), 1)
        }
    }

    public func setTone(_ tone: Double, layer id: UUID) {
        edit(clearsMix: false, isDrag: true) { layers in
            guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
            layers[index].tone = min(max(tone, -1), 1)
        }
    }

    public func setMasterVolume(_ volume: Double) {
        masterVolume = min(max(volume, 0), 1)
        rememberSoon()
        if isPlaying { tick() }
    }

    /// A new duration. While playing it counts from now, as choosing a sleep timer does.
    public func setRule(_ rule: SoundMachineEndRule) {
        store.remember(rule: rule)
        guard isPlaying else {
            self.rule = rule
            return
        }
        self.rule = effective(rule)
        let start = now()
        ruleEnd = self.rule.end(from: start, nextAlarm: nextAlarm(start), calendar: calendar())
        alarmFellAway = false
        endsAt = nil
        tick()
    }

    /// Loads a saved mix into the sheet, playing it if the machine plays.
    public func load(mix: SoundMachineMix) {
        guard canPlay(mix) else {
            problem = Self.unavailableMessage(for: mix)
            return
        }
        problem = nil
        if isPlaying {
            start(mix: mix, rule: rule)
        } else {
            layers = SoundMachinePlan.playable(mix.layers, available: availableSounds, custom: store.customIDs)
            mixName = mix.name
            store.remember(layers: layers)
        }
    }

    /// `isDrag` is a slider moving: many changes a second, so the save waits for it to settle
    /// and Now Playing, whose title it does not change, is left alone.
    private func edit(clearsMix: Bool = true, isDrag: Bool = false, _ change: (inout [SoundMachineLayer]) -> Void) {
        var changed = layers
        change(&changed)
        guard changed != layers else { return }
        layers = changed
        // It worked, so last time's refusal no longer applies.
        problem = nil
        if clearsMix { mixName = nil }
        if isPlaying, !suspended { output?.apply(layers: changed) }
        if isDrag {
            rememberSoon()
        } else {
            store.remember(layers: changed)
            if isPlaying { didChange?() }
        }
    }

    /// Saves the layers and master volume half a second after the last slider move.
    private func rememberSoon() {
        rememberTask?.cancel()
        rememberTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.store.remember(layers: self.layers)
            self.store.remember(masterVolume: self.masterVolume)
        }
    }

    /// "Until my alarm" with no alarm set runs as an hour; the remembered rule stays (spec,
    /// Remembered).
    private func effective(_ rule: SoundMachineEndRule) -> SoundMachineEndRule {
        rule == .untilAlarm && nextAlarm(now()) == nil ? .standard : rule
    }

    // MARK: The clock

    /// The soonest of the rule's end, the next alarm or timer, and a requested stop.
    private func currentEnd(at date: Date) -> Date? {
        if rule == .untilAlarm, !alarmFellAway {
            if let alarm = nextAlarm(date) {
                ruleEnd = alarm
            } else if isPlaying {
                // The alarm it was waiting for went: an hour on, never all night.
                alarmFellAway = true
                ruleEnd = date.addingTimeInterval(SoundMachineEndRule.alarmFallback)
            }
        }
        return [ruleEnd, nextAlarmOrTimer(date), stopRequestedAt].compactMap { $0 }.min()
    }

    /// Works out the end and the level now, and stops when the end has come.
    ///
    /// The end the last tick found is kept to: once an alarm's time has passed, "the next
    /// alarm" is tomorrow's (`nextFire(after:)` is exclusive), so working the end out afresh
    /// would carry the machine past the alarm it had faded out for. An alarm moved or switched
    /// off before its time still moves the end, since that is seen while the end is ahead.
    public func tick() {
        guard isPlaying, var envelope else { return }
        let date = now()
        if let reached = endsAt, date >= reached {
            finish()
            return
        }
        let end = currentEnd(at: date)
        let moved = end != endsAt && (end == nil || endsAt == nil || abs(end!.timeIntervalSince(endsAt!)) > 1)
        endsAt = end
        let level = envelope.level(at: date, end: end)
        self.envelope = envelope
        if let end, date >= end {
            finish()
            return
        }
        if !suspended { output?.setMasterGain(masterVolume * level) }
        // Now Playing shows the time left; tell it when the end moves (an alarm, a new length).
        if moved { didChange?() }
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPlaying else { return }
                // Twenty times a second through a fade, so it is smooth; once a second otherwise,
                // which keeps the pill and the end on time.
                let date = self.now()
                let fading = self.envelope?.isFading(at: date, end: self.endsAt) ?? false
                try? await Task.sleep(for: .milliseconds(fading ? 50 : 1000))
                guard !Task.isCancelled else { return }
                self.tick()
            }
        }
    }
}
