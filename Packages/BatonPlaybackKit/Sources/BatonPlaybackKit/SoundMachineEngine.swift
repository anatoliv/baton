#if !os(watchOS)
import AVFoundation
import AudioToolbox
import os

private let soundMachineLog = Logger(subsystem: "io.tonebox.baton", category: "soundmachine")

/// The Sound Machine's audio: its own `AVAudioEngine`, apart from the music
/// decks so neither can break the other (spec, Code).
///
/// Each layer is a voice: a source (a generator, or a bundled recording looped in its place), a
/// Tone EQ, and a gain the voice ramps itself over two seconds as it comes, goes or changes
/// sound. Voices meet in a master mixer that carries the player's fades, then a peak limiter so
/// four loud layers do not clip.
@MainActor
public final class SoundMachineEngine: SoundMachineOutput, SoundMachineShutdown {
    /// Generated noise is rendered at this rate, in stereo; the engine converts to the device.
    public static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    /// Brings a bundled recording up to the generated sounds' level. The loops are made at
    /// −23 LUFS (`tools/sound-machine/make-loops.py`); the modelled (nature) sounds run at
    /// −20 dBFS RMS, which measures −15.0 (rain), −15.9 (stream), −16.3 (wind), −17.0 (ocean)
    /// and −17.8 LUFS (fireplace). 6.5 dB puts each recording within about 1.5 dB of the sound it stands in for.
    /// The few drops and crackles this takes past full scale stay in floating point until the
    /// master's peak limiter holds them.
    nonisolated static let recordingGainDB: Float = 6.5

    /// The bundled loops' folder, when this build has one (the public source does not).
    public static var bundledAssets: URL? {
        Bundle.main.url(forResource: "SoundMachineAssets", withExtension: nil)
    }

    /// The loops in `directory`, by sound: `<sound>.m4a`, else `<sound>.caf`.
    public nonisolated static func loops(in directory: URL?) -> [SoundMachineSound: URL] {
        guard let directory else { return [:] }
        var found: [SoundMachineSound: URL] = [:]
        for sound in SoundMachineSound.recordable {
            for ext in ["m4a", "caf"] {
                let url = directory.appendingPathComponent("\(sound.rawValue).\(ext)")
                if FileManager.default.fileExists(atPath: url.path) {
                    found[sound] = url
                    break
                }
            }
        }
        return found
    }

    /// What a build can play: every generated sound, and a recording-only one when its loop is
    /// in `directory`.
    public nonisolated static func availableSounds(in directory: URL?) -> Set<SoundMachineSound> {
        SoundMachineSound.generated.union(loops(in: directory).keys)
    }

    /// Told after the engine restarted itself (a device or rate change).
    public var onRestart: (@MainActor () -> Void)?

    private let engine = AVAudioEngine()
    private let master = AVAudioMixerNode()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    private let assets: [SoundMachineSound: URL]
    private let offline: Bool
    private var voices: [UUID: Voice] = [:]
    /// Voices fading out on their way to being detached: a removed layer, a swapped sound.
    private var retiring: [Voice] = []
    private var rampTask: Task<Void, Never>?
    private var wantsRunning = false
    private var configurationObserver: NSObjectProtocol?
    /// How many times a loop file was opened, for the tests.
    private var loopOpenAttempts = 0

    /// What this engine can play. A loop that would not open leaves it after its first try.
    public private(set) var availableSounds: Set<SoundMachineSound>
    /// Loops that would not open: not tried again, so a slider moving does not reopen a file
    /// each step.
    private var unopenable: Set<SoundMachineSound> = []
    /// The person's own sounds' files, by id, and the ones that would not open.
    private var customSoundURL: @MainActor (UUID) -> URL? = { _ in nil }
    private var unopenableCustom: Set<UUID> = []

    /// `assetsDirectory` holds `<sound>.m4a` (or `.caf`) loops. `offlineMaxFrames` renders by
    /// hand instead of to a device, for the tests.
    public init(assetsDirectory: URL? = SoundMachineEngine.bundledAssets, offlineMaxFrames: AVAudioFrameCount? = nil) throws {
        let found = Self.loops(in: assetsDirectory)
        assets = found
        availableSounds = Self.availableSounds(in: assetsDirectory)
        offline = offlineMaxFrames != nil

        engine.attach(master)
        engine.attach(limiter)
        if let offlineMaxFrames {
            try engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: offlineMaxFrames)
        }
        engine.connect(master, to: limiter, format: Self.format)
        engine.connect(limiter, to: engine.mainMixerNode, format: Self.format)
        master.outputVolume = 0

        if !offline {
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleConfigurationChange() }
            }
        }
    }

    /// Removes the device observer. The app keeps one engine for its lifetime; tests call this.
    public func shutdown() {
        stop()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
    }

    // MARK: SoundMachineOutput

    public func start() throws {
        wantsRunning = true
        guard !engine.isRunning else { return }
        engine.prepare()
        var failure: Error?
        if let raised = ObjCException.catching({
            do { try engine.start() } catch { failure = error }
        }) {
            throw SoundMachineEngineError.raised(raised.reason ?? raised.name.rawValue)
        }
        if let failure { throw failure }
        for voice in voices.values { voice.play() }
    }

    public func stop() {
        wantsRunning = false
        rampTask?.cancel()
        rampTask = nil
        for voice in Array(voices.values) + retiring { detach(voice) }
        voices.removeAll()
        retiring.removeAll()
        engine.stop()
    }

    public func setMasterGain(_ gain: Double) {
        master.outputVolume = Float(min(max(gain, 0), 1))
    }

    public func setCustomSoundFiles(_ resolve: @escaping @MainActor (UUID) -> URL?) {
        customSoundURL = resolve
        unopenableCustom = []
    }

    public func apply(layers: [SoundMachineLayer]) {
        let wanted = Dictionary(uniqueKeysWithValues: layers.map { ($0.id, $0) })
        // Gone, or now a different sound: fade the old voice out.
        for (id, voice) in voices where wanted[id]?.source != voice.source {
            voice.target = 0
            retiring.append(voice)
            voices[id] = nil
        }
        for layer in layers {
            if let voice = voices[layer.id] {
                voice.target = Float(layer.volume)
                voice.setTone(layer.tone)
            } else if let voice = makeVoice(for: layer) {
                voices[layer.id] = voice
                voice.target = Float(layer.volume)
                voice.setTone(layer.tone)
                if engine.isRunning { voice.play() }
            }
        }
        startRamping()
    }

    // MARK: Voices

    private func makeVoice(for layer: SoundMachineLayer) -> Voice? {
        var made: Voice?
        switch layer.source {
        case .custom(let id):
            // One of the person's own sounds, prepared like a bundled loop.
            // With no file, or one that will not open, its layer stays silent, as a
            // recording-only sound's does.
            guard !unopenableCustom.contains(id), let url = customSoundURL(id) else { return nil }
            do {
                loopOpenAttempts += 1
                made = try Self.loopVoice(source: layer.source, url: url)
            } catch {
                soundMachineLog.error("custom sound \(id.uuidString, privacy: .public) would not open: \(error.localizedDescription, privacy: .public)")
                unopenableCustom.insert(id)
                return nil
            }
        case .builtIn(let sound):
            // A bundled recording stands in for the generated sound; one that will not open falls
            // back to the generator rather than to silence. A recording-only sound has nothing to
            // fall back to, so it is left out (its layer stays silent) rather than crashing.
            if let url = assets[sound], !unopenable.contains(sound) {
                do {
                    loopOpenAttempts += 1
                    made = try Self.loopVoice(source: layer.source, url: url)
                } catch {
                    soundMachineLog.error("loop \(url.lastPathComponent, privacy: .public) would not open: \(error.localizedDescription, privacy: .public)")
                    unopenable.insert(sound)
                    // A generated sound falls back to its generator; one with none is no longer offered.
                    if sound.isRecordingOnly { availableSounds.remove(sound) }
                }
            }
            if made == nil {
                guard let generator = Self.generatorNode(for: sound) else {
                    soundMachineLog.error("no loop for \(sound.rawValue, privacy: .public), which has no generator")
                    return nil
                }
                made = Voice(source: layer.source, node: generator, player: nil, file: nil, tone: AVAudioUnitEQ(numberOfBands: 2))
            }
        }
        guard let voice = made else { return nil }
        engine.attach(voice.node)
        engine.attach(voice.gain)
        let sourceFormat = voice.file?.processingFormat ?? Self.format
        if let tone = voice.tone {
            Voice.configure(tone)
            if voice.file != nil { tone.globalGain = Self.recordingGainDB }
            engine.attach(tone)
            engine.connect(voice.node, to: tone, format: sourceFormat)
            engine.connect(tone, to: voice.gain, format: sourceFormat)
        } else {
            engine.connect(voice.node, to: voice.gain, format: sourceFormat)
        }
        engine.connect(voice.gain, to: master, format: Self.format)
        voice.gain.outputVolume = 0
        voice.onLoopPass = { [weak self, weak voice] in
            guard let self, let voice, self.engine.isRunning else { return }
            voice.scheduleLoop(passes: 1)
        }
        return voice
    }

    /// A voice that loops `url` from disk.
    private static func loopVoice(source: SoundMachineSource, url: URL) throws -> Voice {
        let file = try AVAudioFile(forReading: url)
        let player = AVAudioPlayerNode()
        return Voice(source: source, node: player, player: player, file: file, tone: AVAudioUnitEQ(numberOfBands: 2))
    }

    private func detach(_ voice: Voice) {
        voice.halt()
        for node in [voice.node, voice.tone, voice.gain].compactMap({ $0 }) {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
    }

    /// Moves every voice toward its target, the whole range in two seconds, and detaches the
    /// retiring ones once silent. Runs only while something is moving.
    private func startRamping() {
        guard rampTask == nil else { return }
        rampTask = Task { @MainActor [weak self] in
            let interval: TimeInterval = 0.025
            let step = Float(interval / SoundMachinePlan.quickFade)
            while !Task.isCancelled {
                guard let self else { return }
                var moving = false
                for voice in Array(self.voices.values) + self.retiring {
                    let level = voice.gain.outputVolume
                    if abs(level - voice.target) > 0.0001 {
                        voice.gain.outputVolume = level < voice.target
                            ? min(voice.target, level + step) : max(voice.target, level - step)
                        moving = true
                    }
                }
                let silent = self.retiring.filter { $0.gain.outputVolume <= 0.0001 }
                for voice in silent { self.detach(voice) }
                self.retiring.removeAll { voice in silent.contains { $0 === voice } }
                if !moving && self.retiring.isEmpty {
                    self.rampTask = nil
                    return
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func handleConfigurationChange() {
        guard wantsRunning else { return }
        soundMachineLog.info("audio configuration changed, restarting")
        do {
            engine.prepare()
            try engine.start()
            for voice in voices.values {
                voice.halt()
                voice.play()
            }
            onRestart?()
        } catch {
            soundMachineLog.error("restart after configuration change failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The node that makes `sound`: a noise, or a model of the real thing. Nil for a sound that
    /// only exists as a recording.
    private static func generatorNode(for sound: SoundMachineSound) -> AVAudioSourceNode? {
        let seed = UInt32.random(in: 1 ... UInt32.max)
        let model: SoundMachineGenerator
        switch sound {
        case .white: model = NoiseSource(color: .white, seed: seed)
        case .pink: model = NoiseSource(color: .pink, seed: seed)
        case .brown: model = NoiseSource(color: .brown, seed: seed)
        case .fan: model = NoiseSource(color: .fan, seed: seed)
        case .rain: model = RainGenerator(seed: seed)
        case .stream: model = StreamGenerator(seed: seed)
        case .ocean: model = OceanGenerator(seed: seed)
        case .fireplace: model = FireplaceGenerator(seed: seed)
        case .wind: model = WindGenerator(seed: seed)
        case .hairdryer: model = NoiseSource(color: .hairDryer, seed: seed)
        case .dryer, .tent, .thunder, .lake, .cave, .underwater, .waterfall, .shower, .forest, .frogs, .crickets,
             .summernight, .snowstorm, .chimes, .clock, .purr, .train, .intercity, .airplane:
            return nil
        }
        return modelNode(model, format: format)
    }

    /// A generator's render block, built outside the main actor so it carries no isolation a
    /// render thread would trip on. It writes both channels at once.
    nonisolated private static func modelNode(_ model: SoundMachineGenerator, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { @Sendable _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            model.render(left: left, right: right, frames: Int(frameCount))
            return noErr
        }
    }

    #if os(macOS)
    /// The device the output unit renders to now.
    public var outputDeviceID: AudioDeviceID { engine.outputNode.auAudioUnit.deviceID }

    /// Sends the machine where Baton's music goes (spec, Mac): the output picker routes the
    /// music engine, speech and this from one place. `nil` follows the system default. The
    /// engine stops to re-point its output unit, then starts again with its voices.
    public func setOutputDevice(_ deviceID: AudioDeviceID?) {
        guard !offline else { return }
        let unit = engine.outputNode.auAudioUnit
        let target = deviceID ?? AudioOutputDevices.defaultOutputDeviceID()
        guard target != 0, unit.deviceID != target else { return }
        let wasRunning = engine.isRunning
        if wasRunning { engine.stop() }
        do {
            try unit.setDeviceID(target)
        } catch {
            soundMachineLog.error("output device \(target) refused: \(error.localizedDescription, privacy: .public)")
        }
        guard wasRunning else { return }
        do {
            try engine.start()
            for voice in voices.values {
                voice.halt()
                voice.play()
            }
            onRestart?()
        } catch {
            soundMachineLog.error("restart on the new device failed: \(error.localizedDescription, privacy: .public)")
        }
    }
    #endif

    // MARK: Tests

    /// Renders `frames` by hand (offline engines only), for the tests.
    public func renderForTesting(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames) else {
            throw SoundMachineEngineError.raised("no buffer")
        }
        let status = try engine.renderOffline(frames, to: buffer)
        guard status == .success else { throw SoundMachineEngineError.raised("render status \(status.rawValue)") }
        return buffer
    }

    /// Settles every ramp at once, for the tests.
    public func finishRampsForTesting() {
        rampTask?.cancel()
        rampTask = nil
        for voice in voices.values { voice.gain.outputVolume = voice.target }
        for voice in retiring { detach(voice) }
        retiring.removeAll()
    }

    /// Whether `sound` is playing from a bundled recording rather than its generator.
    public func playsRecordingForTesting(_ sound: SoundMachineSound) -> Bool {
        playsRecordingForTesting(.builtIn(sound))
    }

    /// Whether `source` is playing from a file: a bundled loop or one of the person's sounds.
    public func playsRecordingForTesting(_ source: SoundMachineSource) -> Bool {
        voices.values.contains { $0.source == source && $0.file != nil }
    }

    public var voiceCountForTesting: Int { voices.count + retiring.count }

    public var loopOpenAttemptsForTesting: Int { loopOpenAttempts }
}

public enum SoundMachineEngineError: Error, LocalizedError {
    case raised(String)
    public var errorDescription: String? {
        switch self {
        case .raised(let reason): return reason
        }
    }
}

/// One layer's nodes.
@MainActor
private final class Voice {
    let source: SoundMachineSource
    let node: AVAudioNode
    var player: AVAudioPlayerNode?
    let file: AVAudioFile?
    let tone: AVAudioUnitEQ?
    let gain = AVAudioMixerNode()
    var target: Float = 0
    var onLoopPass: (@MainActor () -> Void)?
    private var generation = 0

    init(source: SoundMachineSource, node: AVAudioNode, player: AVAudioPlayerNode?, file: AVAudioFile?, tone: AVAudioUnitEQ?) {
        self.source = source
        self.node = node
        self.player = player
        self.file = file
        self.tone = tone
    }

    static func configure(_ eq: AVAudioUnitEQ) {
        let low = eq.bands[0]
        low.filterType = .lowShelf
        low.frequency = 300
        low.bypass = false
        let high = eq.bands[1]
        high.filterType = .highShelf
        high.frequency = 3_000
        high.bypass = false
        eq.globalGain = 0
    }

    /// Tone −1 (darker) to 1 (brighter): a gentle tilt, more cut than boost.
    func setTone(_ value: Double) {
        guard let tone else { return }
        let t = Float(min(max(value, -1), 1))
        if t < 0 {
            tone.bands[0].gain = -t * 4
            tone.bands[1].gain = t * 15
        } else {
            tone.bands[0].gain = -t * 6
            tone.bands[1].gain = t * 6
        }
    }

    func play() {
        guard let player, file != nil else { return }
        scheduleLoop(passes: 2)
        player.play()
    }

    func halt() {
        generation += 1
        player?.stop()
    }

    /// Queues the loop `passes` more times. Two stay queued, so the seam is the file's own and
    /// never waits on the main thread; each pass consumed queues the next. The file is read
    /// from disk as it plays, not decoded into memory (spec, Playback of a loop).
    func scheduleLoop(passes: Int) {
        guard let player, let file else { return }
        let current = generation
        for _ in 0 ..< passes {
            player.scheduleFile(file, at: nil, completionCallbackType: .dataConsumed) { @Sendable [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current else { return }
                    self.onLoopPass?()
                }
            }
        }
    }
}

#endif
