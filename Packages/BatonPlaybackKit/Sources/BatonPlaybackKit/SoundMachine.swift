import BatonSubsonicKit
import Foundation
import Observation
import os

// The Sound Machine: a steady sound, or a mix of up to
// four, played for a chosen time on its own or under Baton's music. This file is the part with
// no audio in it: the sounds, a mix's layers, the end rules, the fade envelope and the store.
// `SoundMachinePlayer` runs it; `SoundMachineEngine` makes the sound.

/// One sound the machine can play. Most are generated and always there: the noises and the
/// fan by filters, the nature sounds by models of how they are made (`SoundMachineWater.swift`,
/// `SoundMachineFireWind.swift`). A build that bundles a recorded loop for a nature sound plays
/// the recording instead; the public source has none (spec, Sounds and assets).
/// Thunder, Waterfall, Crickets and Train exist only as recordings, and so do
/// Dryer, Tent Rain, Forest, Frogs, Cat Purr, Intercity and Airplane, and
/// Lake, Sea Cave, Underwater, Shower, Summer Night, Snowstorm, Wind Chimes and Clock
/// a build without their loop does not offer them. Hair Dryer is generated,
/// like the noises.
///
/// The order is the grid's: the case names are what is saved, so reordering is safe.
public enum SoundMachineSound: String, Codable, CaseIterable, Sendable, Identifiable {
    case white, pink, brown, fan, hairdryer, dryer
    case rain, tent, thunder, ocean, lake, cave, underwater, stream, waterfall, shower, fireplace, forest, frogs,
         crickets, summernight, wind, snowstorm, chimes, clock, purr
    case train, intercity, airplane

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .white: return "White"
        case .pink: return "Pink"
        case .brown: return "Brown"
        case .rain: return "Rain"
        case .ocean: return "Ocean"
        case .stream: return "Stream"
        case .fan: return "Fan"
        case .fireplace: return "Fireplace"
        case .wind: return "Wind"
        case .thunder: return "Thunder"
        case .waterfall: return "Waterfall"
        case .crickets: return "Crickets"
        case .train: return "Train"
        case .dryer: return "Dryer"
        case .tent: return "Tent Rain"
        case .forest: return "Forest"
        case .frogs: return "Frogs"
        case .purr: return "Cat Purr"
        case .intercity: return "Intercity"
        case .airplane: return "Airplane"
        case .hairdryer: return "Hair Dryer"
        case .lake: return "Lake"
        case .cave: return "Sea Cave"
        case .underwater: return "Underwater"
        case .shower: return "Shower"
        case .summernight: return "Summer Night"
        case .snowstorm: return "Snowstorm"
        case .chimes: return "Wind Chimes"
        case .clock: return "Clock"
        }
    }

    public var symbol: String {
        switch self {
        case .white: return "waveform"
        case .pink: return "waveform.path"
        case .brown: return "water.waves"
        case .rain: return "cloud.rain"
        case .ocean: return "water.waves"
        case .stream: return "drop"
        case .fan: return "fan"
        case .fireplace: return "flame"
        case .wind: return "wind"
        case .thunder: return "cloud.bolt.rain"
        case .waterfall: return "water.waves.and.arrow.down"
        case .crickets: return "moon.stars"
        case .train: return "train.side.front.car"
        case .dryer: return "dryer"
        case .tent: return "tent"
        case .forest: return "tree"
        case .frogs: return "lizard"
        case .purr: return "cat"
        case .intercity: return "tram"
        case .airplane: return "airplane"
        case .hairdryer: return "wind.circle"
        case .lake: return "sailboat"
        case .cave: return "mountain.2"
        case .underwater: return "bubbles.and.sparkles"
        case .shower: return "shower"
        case .summernight: return "moon"
        case .snowstorm: return "cloud.snow"
        case .chimes: return "bell"
        case .clock: return "clock"
        }
    }

    /// The sounds a bundled recording in `SoundMachineAssets/<sound>.m4a` may stand in for, or,
    /// for the recording-only ones, provide. The same names as `make-loops.py`'s `SOUNDS`. Fan
    /// is here so a recorded fan, if one is approved, stands in for the generated one.
    public static let recordable: [SoundMachineSound] = [.fan, .dryer, .rain, .tent, .thunder, .ocean, .lake, .cave,
                                                         .underwater, .stream, .waterfall, .shower, .fireplace, .forest,
                                                         .frogs, .crickets, .summernight, .wind, .snowstorm, .chimes,
                                                         .clock, .purr, .train, .intercity, .airplane]

    /// The sounds with no generator: a build plays them only from a bundled loop.
    public static let recordingOnly: Set<SoundMachineSound> = [.dryer, .tent, .thunder, .lake, .cave, .underwater,
                                                               .waterfall, .shower, .forest, .frogs, .crickets,
                                                               .summernight, .snowstorm, .chimes, .clock, .purr,
                                                               .train, .intercity, .airplane]

    /// What every build can play, with no loops at all.
    public static let generated: Set<SoundMachineSound> = Set(allCases).subtracting(recordingOnly)

    public var isRecordingOnly: Bool { Self.recordingOnly.contains(self) }

    /// What to say when this build has no loop for a recording-only sound.
    public var unavailableMessage: String { "\(title) isn't in this version of Baton." }

    /// The three colours of noise, which the sheet and the menus show as one Noise choice
    /// Each stays its own sound to the mixes, intents and MCP.
    public static let noiseColors: [SoundMachineSound] = [.white, .pink, .brown]

    public var isNoiseColor: Bool { Self.noiseColors.contains(self) }
}

/// What a layer plays: one of Baton's sounds, or one the person added (
/// specs/sound-machine-custom-sounds.md). Stored as one string under a layer's `sound` key, a
/// built-in sound's name or `custom:<uuid>`, so an older build reads one of the person's sounds
/// as it reads a sound it does not know: it leaves that layer out and keeps the original aside.
public enum SoundMachineSource: Hashable, Codable, Sendable {
    case builtIn(SoundMachineSound)
    case custom(UUID)

    private static let customPrefix = "custom:"

    /// What is written: "rain", or "custom:<uuid>".
    public var storageName: String {
        switch self {
        case .builtIn(let sound): return sound.rawValue
        case .custom(let id): return Self.customPrefix + id.uuidString
        }
    }

    public init?(storageName: String) {
        if let sound = SoundMachineSound(rawValue: storageName) {
            self = .builtIn(sound)
        } else if storageName.hasPrefix(Self.customPrefix),
                  let id = UUID(uuidString: String(storageName.dropFirst(Self.customPrefix.count))) {
            self = .custom(id)
        } else {
            return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        guard let source = SoundMachineSource(storageName: name) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "unknown sound \(name)"))
        }
        self = source
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storageName)
    }

    /// The built-in sound, nil for one of the person's.
    public var sound: SoundMachineSound? {
        if case .builtIn(let sound) = self { return sound }
        return nil
    }

    public var customID: UUID? {
        if case .custom(let id) = self { return id }
        return nil
    }

    public var isNoiseColor: Bool { sound?.isNoiseColor ?? false }
}

/// What the sheet's grid, its swap menus, Add to Mix and the menus offer: one Noise, whose
/// colour is chosen inside it, then every other sound on its own, then the
/// person's own sounds, which the grid leaves to its Your Sounds row.
public enum SoundMachineChoice: Hashable, Identifiable, Sendable {
    case noise
    case sound(SoundMachineSound)
    case custom(UUID)

    /// The choice a sound belongs to: White, Pink and Brown are all Noise.
    public init(_ sound: SoundMachineSound) {
        self = sound.isNoiseColor ? .noise : .sound(sound)
    }

    public init(_ source: SoundMachineSource) {
        switch source {
        case .builtIn(let sound): self.init(sound)
        case .custom(let id): self = .custom(id)
        }
    }

    /// "noise", the sound's own name, or "custom-<uuid>", for accessibility identifiers.
    public var id: String {
        switch self {
        case .noise: return "noise"
        case .sound(let sound): return sound.rawValue
        case .custom(let id): return "custom-\(id.uuidString)"
        }
    }

    /// The built-in title. One of the person's sounds is named by the store
    /// (`SoundMachinePlayer.title(of:)`); this is only its stand-in.
    public var title: String {
        switch self {
        case .noise: return "Noise"
        case .sound(let sound): return sound.title
        case .custom: return SoundMachineCustomSound.placeholderName
        }
    }

    public var symbol: String {
        switch self {
        case .noise: return "waveform"
        case .sound(let sound): return sound.symbol
        case .custom: return SoundMachineCustomSound.symbol
        }
    }

    public func contains(_ sound: SoundMachineSound) -> Bool {
        SoundMachineChoice(sound) == self
    }

    public func contains(_ source: SoundMachineSource) -> Bool {
        SoundMachineChoice(source) == self
    }

    /// Noise first, then the other sounds in their order, leaving out what this build lacks.
    public static func all(available: Set<SoundMachineSound>) -> [SoundMachineChoice] {
        var choices: [SoundMachineChoice] = []
        for sound in SoundMachineSound.allCases where available.contains(sound) {
            let choice = SoundMachineChoice(sound)
            if !choices.contains(choice) { choices.append(choice) }
        }
        return choices
    }
}

/// One sound in a mix, with its own volume and Tone.
public struct SoundMachineLayer: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// What it plays, written under the `sound` key it always had.
    public var source: SoundMachineSource
    /// 0 to 1.
    public var volume: Double
    /// −1 (darker) to 1 (brighter); 0 is the sound as made.
    public var tone: Double

    /// A new layer starts at half volume (spec, Volume).
    public static let defaultVolume = 0.5

    private enum CodingKeys: String, CodingKey {
        case id, source = "sound", volume, tone
    }

    public init(id: UUID = UUID(), sound: SoundMachineSound, volume: Double = SoundMachineLayer.defaultVolume, tone: Double = 0) {
        self.init(id: id, source: .builtIn(sound), volume: volume, tone: tone)
    }

    public init(id: UUID = UUID(), source: SoundMachineSource, volume: Double = SoundMachineLayer.defaultVolume, tone: Double = 0) {
        self.id = id
        self.source = source
        self.volume = min(max(volume, 0), 1)
        self.tone = min(max(tone, -1), 1)
    }

    /// The built-in sound, nil for one of the person's.
    public var sound: SoundMachineSound? { source.sound }
}

/// A sound the person added: prepared
/// like the bundled loops and kept as `<id>.m4a` in the store's folder.
public struct SoundMachineCustomSound: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var fileName: String
    /// The loop's length, seconds.
    public var duration: TimeInterval
    public var addedAt: Date
    /// Where it came from: the file's name or the link's host.
    public var origin: String?

    /// What stands in for a name the store does not have.
    public static let placeholderName = "Your Sound"
    /// One symbol for all of them in a menu; the grid shows them by name instead (owner: no
    /// row of identical icons).
    public static let symbol = "music.note"
    /// At most thirty, about 400 MB at ten minutes each.
    public static let limit = 30
    public static let longestName = 60

    public init(id: UUID = UUID(), name: String, fileName: String, duration: TimeInterval, addedAt: Date = Date(), origin: String? = nil) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.duration = duration
        self.addedAt = addedAt
        self.origin = origin
    }

    public var source: SoundMachineSource { .custom(id) }
}

/// A saved mix: a name and its layers.
public struct SoundMachineMix: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var layers: [SoundMachineLayer]

    public init(id: UUID = UUID(), name: String, layers: [SoundMachineLayer]) {
        self.id = id
        self.name = name
        self.layers = layers
    }
}

/// How long the machine plays.
public enum SoundMachineEndRule: Codable, Equatable, Hashable, Sendable {
    case minutes(Int)
    case untilTime(hour: Int, minute: Int)
    /// The next Baton alarm (alarms only, not the Timer).
    case untilAlarm
    case keepPlaying

    /// The presets, the music sleep timer's own list so the two stay one list.
    public static var presets: [SoundMachineEndRule] { SleepTimerOptions.minutes.map { .minutes($0) } }

    /// The longest a timed run can be, the sleep timer's own cap (`maxSleepTimerMinutes`).
    public static let longestMinutes = 24 * 60

    /// The first default: an hour.
    public static let standard: SoundMachineEndRule = .minutes(60)

    /// With "Until my alarm" and no alarm left, the machine ends an hour on, never all night
    /// by accident.
    public static let alarmFallback: TimeInterval = 3600

    /// When this rule ends a run started at `start`; nil plays on. `nextAlarm` is the next
    /// Baton alarm, if any.
    public func end(from start: Date, nextAlarm: Date?, calendar: Calendar) -> Date? {
        switch self {
        case .minutes(let minutes):
            return start.addingTimeInterval(TimeInterval(min(max(minutes, 1), Self.longestMinutes)) * 60)
        case .untilTime(let hour, let minute):
            return Self.nextOccurrence(hour: hour, minute: minute, after: start, calendar: calendar)
        case .untilAlarm:
            return nextAlarm ?? start.addingTimeInterval(Self.alarmFallback)
        case .keepPlaying:
            return nil
        }
    }

    /// The next time the clock reads `hour:minute`, at least a minute after `date`, as the
    /// alarm wheel takes a time. Wall clock, so a DST change moves it with the clock.
    public static func nextOccurrence(hour: Int, minute: Int, after date: Date, calendar: Calendar) -> Date? {
        let earliest = date.addingTimeInterval(60)
        var parts = DateComponents()
        parts.hour = hour
        parts.minute = minute
        parts.second = 0
        return calendar.nextDate(after: earliest.addingTimeInterval(-1), matching: parts,
                                 matchingPolicy: .nextTime, direction: .forward)
    }

    public func label(calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .minutes(let minutes): return SleepTimerOptions.label(minutes)
        case .untilTime(let hour, let minute): return "Until \(SoundMachinePlan.clock(hour: hour, minute: minute, calendar: calendar))"
        case .untilAlarm: return "Until my alarm"
        case .keepPlaying: return "Keep playing"
        }
    }

    /// A short form for a chip.
    public var chip: String {
        switch self {
        case .minutes(let minutes): return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) hr"
        case .untilTime: return "Until…"
        case .untilAlarm: return "Alarm"
        case .keepPlaying: return "On"
        }
    }
}

/// The rules with no state: titles, the pill's text, the limits.
public enum SoundMachinePlan {
    /// At most four layers (spec, Mixer).
    public static let maxLayers = 4
    /// At most twenty saved mixes.
    public static let maxMixes = 20
    /// Master volume to start with: low (spec, Volume; the research's safety note).
    public static let defaultMasterVolume = 0.3
    /// ✕, Stop, and a layer coming, going or changing sound.
    public static let quickFade: TimeInterval = 2
    public static let longestFadeIn: TimeInterval = 10
    public static let longestFadeOut: TimeInterval = 60

    /// "Rain", "Rain + Brown", "Rain + Brown + 2", or the saved mix's name. `names` holds the
    /// person's own sounds' names.
    public static func title(_ layers: [SoundMachineLayer], mixName: String?, names: [UUID: String] = [:]) -> String {
        if let mixName, !mixName.isEmpty { return mixName }
        let names = layers.map { name(of: $0.source, names: names) }
        guard !names.isEmpty else { return "Sound Machine" }
        if names.count <= 2 { return names.joined(separator: " + ") }
        return names.prefix(2).joined(separator: " + ") + " + \(names.count - 2)"
    }

    /// What follows the title on the pill: "42 min", "until 6:30", "on".
    public static func remaining(until end: Date?, now: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        guard let end else { return "on" }
        let seconds = max(0, end.timeIntervalSince(now))
        if seconds > 3 * 3600 {
            let parts = calendar.dateComponents([.hour, .minute], from: end)
            return "until " + clock(hour: parts.hour ?? 0, minute: parts.minute ?? 0, calendar: calendar)
        }
        if seconds < 60 { return "\(Int(seconds.rounded(.up)))s" }
        let minutes = Int((seconds / 60).rounded(.up))
        return minutes < 60 ? "\(minutes) min" : String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    static func clock(hour: Int, minute: Int, calendar: Calendar) -> String {
        var parts = DateComponents()
        parts.hour = hour
        parts.minute = minute
        let date = calendar.date(from: parts) ?? Date()
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .autoupdatingCurrent
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }

    /// A sound's name: the built-in title, or the person's name for one of theirs.
    public static func name(of source: SoundMachineSource, names: [UUID: String]) -> String {
        switch source {
        case .builtIn(let sound): return sound.title
        case .custom(let id): return names[id] ?? SoundMachineCustomSound.placeholderName
        }
    }

    /// Layers with nothing this build cannot play, at most four. Empty becomes Pink alone.
    /// `custom` is the person's sounds still in the store.
    public static func playable(_ layers: [SoundMachineLayer], available: Set<SoundMachineSound>,
                                custom: Set<UUID> = []) -> [SoundMachineLayer] {
        let kept = Array(layers.filter { layer in
            switch layer.source {
            case .builtIn(let sound): return available.contains(sound)
            case .custom(let id): return custom.contains(id)
            }
        }.prefix(maxLayers))
        return kept.isEmpty ? [SoundMachineLayer(sound: .pink)] : kept
    }
}

/// The machine's overall level over a run: a fade in at the start and a fade out that lands
/// on the end. No audio; `SoundMachinePlayer` applies what it gives.
///
/// The fade out is anchored when it begins (its start time and the level then), so an end
/// that moves sooner part-way through (an alarm, ✕) carries the fade on from where it is to
/// the new end instead of jumping (spec, Fades).
public struct SoundMachineEnvelope: Equatable, Sendable {
    public let startedAt: Date
    public let fadeIn: TimeInterval
    /// Where the fade in rises from: 0 from silence, the level found by a replacement.
    public let fadeInFrom: Double
    private var fadeOut: Anchor?
    private var lastOut: Double = 1
    private var lastTime: Date?

    private struct Anchor: Equatable, Sendable {
        var start: Date
        var level: Double
        var end: Date
    }

    /// `plannedEnd` is the end known at the start, for the fade in's length. `replacingAt` is
    /// the level of a run this one replaces: it starts there and rises to full over the quick
    /// fade, so a replacement mid-fade neither drops to silence nor jumps up; at full it
    /// stays at full.
    public init(startedAt: Date, plannedEnd: Date?, replacingAt level: Double? = nil) {
        self.startedAt = startedAt
        if let level {
            fadeInFrom = min(max(level, 0), 1)
            fadeIn = fadeInFrom < 1 ? SoundMachinePlan.quickFade : 0
        } else {
            let total = plannedEnd.map { max(0, $0.timeIntervalSince(startedAt)) }
            fadeInFrom = 0
            fadeIn = total.map { min(SoundMachinePlan.longestFadeIn, $0 / 4) } ?? SoundMachinePlan.longestFadeIn
        }
    }

    /// The fade out for a run from `startedAt` to `end`: a minute, or half the run if shorter.
    public func fadeOutLength(to end: Date) -> TimeInterval {
        min(SoundMachinePlan.longestFadeOut, max(0, end.timeIntervalSince(startedAt)) / 2)
    }

    /// The level, 0 to 1, at `now` for a run ending at `end` (nil plays on).
    public mutating func level(at now: Date, end: Date?) -> Double {
        let elapsed = now.timeIntervalSince(startedAt)
        let step = lastTime.map { max(0, now.timeIntervalSince($0)) } ?? 0
        lastTime = now
        let fadeInLevel = fadeIn > 0 ? fadeInFrom + (1 - fadeInFrom) * min(max(elapsed / fadeIn, 0), 1) : 1
        guard let end else {
            fadeOut = nil
            lastOut = 1
            return fadeInLevel
        }
        let remaining = end.timeIntervalSince(now)
        guard remaining > 0 else {
            lastOut = 0
            return 0
        }
        let length = fadeOutLength(to: end)
        if let anchor = fadeOut, anchor.end != end {
            // The end moved. Sooner, or later but still inside a fade: carry on from here.
            // Later and clear of the fade (an alarm switched off): no fade yet.
            fadeOut = (end < anchor.end || remaining <= length) ? Anchor(start: now, level: lastOut, end: end) : nil
        }
        if fadeOut == nil, remaining <= length {
            fadeOut = Anchor(start: now, level: lastOut, end: end)
        }
        var outLevel = 1.0
        if let anchor = fadeOut {
            let span = anchor.end.timeIntervalSince(anchor.start)
            outLevel = span > 0 ? anchor.level * min(max(remaining / span, 0), 1) : 0
        } else {
            // Back clear of a fade that was under way: rise again over the quick fade.
            outLevel = min(1, lastOut + step / SoundMachinePlan.quickFade)
        }
        lastOut = outLevel
        return fadeInLevel * outLevel
    }

    /// Whether the level is changing now, so the player ticks fast enough to make it smooth.
    public func isFading(at now: Date, end: Date?) -> Bool {
        if now.timeIntervalSince(startedAt) < fadeIn { return true }
        if fadeOut != nil || lastOut < 1 { return true }
        guard let end else { return false }
        return end.timeIntervalSince(now) <= fadeOutLength(to: end)
    }
}

/// What the machine remembers and the saved mixes, in Baton's defaults domain (device-local,
/// not in `PreferenceSync.syncedKeys`, like the alarms).
@MainActor
@Observable
public final class SoundMachineStore {
    public private(set) var layers: [SoundMachineLayer]
    public private(set) var masterVolume: Double
    public private(set) var rule: SoundMachineEndRule
    public private(set) var mixes: [SoundMachineMix]
    /// The colour the Noise tile plays: the last one used, Pink at first.
    public private(set) var noiseColor: SoundMachineSound
    /// Each sound's Tone when it last played, so switching back to it keeps it.
    public private(set) var tones: [SoundMachineSource: Double]
    /// The person's own sounds, in the order added.
    public private(set) var customSounds: [SoundMachineCustomSound]
    /// Where their files are: `Application Support/Baton/Sound Machine` in the apps. Nil (the
    /// tests' default) adds nothing.
    public let customDirectory: URL?

    public static let storageKey = "baton.soundMachine.v1"
    /// The apps' folder for the person's sounds: `Sound Machine` in Baton's support folder (a
    /// probe's redirected one under `-baton.defaultsSuite`). Not created until a sound is added.
    public static var defaultCustomDirectory: URL {
        BatonStorage.directory(for: BatonStorage.current).appendingPathComponent("Sound Machine", isDirectory: true)
    }
    /// The person's sounds, a key of their own so an older build that rewrites the snapshot
    /// above cannot drop them (specs/sound-machine-custom-sounds.md, Data and storage).
    public static let customStorageKey = "baton.soundMachine.custom.v1"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let customKey: String

    private var unreadableKey: String { key + ".unreadable" }

    /// What is written. `noiseColor` is written as its name; `tones` by sound name.
    private struct Snapshot: Encodable {
        var layers: [SoundMachineLayer]
        var masterVolume: Double
        var rule: SoundMachineEndRule
        var mixes: [SoundMachineMix]
        var noiseColor: SoundMachineSound
        var tones: [String: Double]
    }

    /// What is read, leaving out only what this build cannot read: a
    /// layer of a sound it does not know, that layer in a saved mix, a mix with nothing else, an
    /// unknown noise colour or Tone. A strict read failed the whole snapshot on one unknown
    /// sound, and Baton 1.5.28 then started over and saved, losing every saved mix.
    private struct Read: Decodable {
        var layers: [SoundMachineLayer] = []
        var masterVolume: Double?
        var rule: SoundMachineEndRule?
        var mixes: [SoundMachineMix] = []
        var noiseColor: SoundMachineSound?
        var tones: [SoundMachineSource: Double] = [:]
        /// Something was left out, so the original is worth keeping for a build that knows more.
        var leftOut = false

        private enum Keys: String, CodingKey { case layers, masterVolume, rule, mixes, noiseColor, tones }
        private enum MixKeys: String, CodingKey { case id, name, layers }

        /// One element that may not decode; decoding it always moves past it.
        private struct Maybe<T: Decodable>: Decodable {
            let value: T?
            init(from decoder: Decoder) throws { value = try? T(from: decoder) }
        }

        private struct StoredMix: Decodable {
            let mix: SoundMachineMix?
            let leftOut: Bool
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: MixKeys.self)
                let id = try c.decode(UUID.self, forKey: .id)
                let name = try c.decode(String.self, forKey: .name)
                let all = try c.decode([Maybe<SoundMachineLayer>].self, forKey: .layers)
                let layers = all.compactMap(\.value)
                leftOut = layers.count != all.count
                mix = layers.isEmpty ? nil : SoundMachineMix(id: id, name: name, layers: layers)
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            let allLayers = (try? c.decode([Maybe<SoundMachineLayer>].self, forKey: .layers)) ?? []
            layers = allLayers.compactMap(\.value)
            masterVolume = try? c.decode(Double.self, forKey: .masterVolume)
            rule = try? c.decode(SoundMachineEndRule.self, forKey: .rule)
            let allMixes = (try? c.decode([Maybe<StoredMix>].self, forKey: .mixes)) ?? []
            mixes = allMixes.compactMap { $0.value?.mix }
            if let name = try? c.decode(String.self, forKey: .noiseColor),
               let color = SoundMachineSound(rawValue: name), color.isNoiseColor {
                noiseColor = color
            }
            let allTones = (try? c.decode([String: Double].self, forKey: .tones)) ?? [:]
            for (name, tone) in allTones {
                if let source = SoundMachineSource(storageName: name) { tones[source] = min(max(tone, -1), 1) }
            }
            leftOut = layers.count != allLayers.count
                || allMixes.contains { $0.value?.mix == nil || $0.value?.leftOut == true }
                || (rule == nil && c.contains(.rule))
                || (masterVolume == nil && c.contains(.masterVolume))
                || (noiseColor == nil && c.contains(.noiseColor))
                || tones.count != allTones.count
        }
    }

    public init(defaults: UserDefaults = BatonStorage.defaults, key: String = SoundMachineStore.storageKey,
                customDirectory: URL? = nil) {
        self.defaults = defaults
        self.key = key
        customKey = key == Self.storageKey ? Self.customStorageKey : key + ".custom"
        self.customDirectory = customDirectory
        layers = [SoundMachineLayer(sound: .pink)]
        masterVolume = SoundMachinePlan.defaultMasterVolume
        rule = .standard
        mixes = []
        noiseColor = .pink
        tones = [:]
        customSounds = []
        var customRead = true
        if let data = defaults.data(forKey: customKey) {
            if let sounds = try? JSONDecoder().decode([SoundMachineCustomSound].self, from: data) {
                customSounds = sounds
            } else {
                // Left as it is: a later build may read it. Nothing is pruned against a list
                // that could not be read.
                customRead = false
                Logger(subsystem: "io.tonebox.baton", category: "soundmachine")
                    .error("the custom sounds list could not be read; left in place")
            }
        }
        if let data = defaults.data(forKey: key) {
            if let read = try? JSONDecoder().decode(Read.self, from: data) {
                if !read.layers.isEmpty { layers = Array(read.layers.prefix(SoundMachinePlan.maxLayers)) }
                if let volume = read.masterVolume { masterVolume = min(max(volume, 0), 1) }
                if let rule = read.rule { self.rule = rule }
                mixes = read.mixes
                tones = read.tones
                // Settings from before the Noise tile name no colour: the remembered noise layer's.
                noiseColor = read.noiseColor ?? layers.first(where: { $0.source.isNoiseColor })?.sound ?? .pink
                if read.leftOut { keepAside(data) }
            } else {
                // Damaged, or not a snapshot at all: keep it aside, as the alarms do.
                keepAside(data)
            }
        }
        recoverMixes()
        if customRead { dropMissingCustomSounds() }
    }

    /// Keeps `data` under the `.unreadable` key, unless a copy is already there: that one may be
    /// the only place an older build's mixes still are.
    private func keepAside(_ data: Data) {
        guard defaults.data(forKey: unreadableKey) == nil else { return }
        defaults.set(data, forKey: unreadableKey)
        Logger(subsystem: "io.tonebox.baton", category: "soundmachine")
            .error("Sound machine settings this build cannot fully read were kept aside under \(self.key, privacy: .public).unreadable")
    }

    /// A copy kept aside that this build now reads in full (an older Baton set aside settings
    /// naming a sound it did not know): its saved mixes come back beside the ones saved since,
    /// then the copy goes. A copy still not readable in full stays for a build that can.
    ///
    /// Each set-aside mix:
    /// - the same mix here (same id) whose layers are all still in the copy's, so it lost some
    ///   in a read that left them out: the copy's fuller layers come back in its place;
    /// - one here with the same sounds, volumes and Tones, under any name: already back;
    /// - otherwise it is added, under its own name or, when that is taken, "Name (2)", and with
    ///   a new id when its id is already used here (renamed and changed since), so no two mixes
    ///   share one. One that does not fit under twenty keeps the copy.
    private func recoverMixes() {
        guard let data = defaults.data(forKey: unreadableKey),
              let read = try? JSONDecoder().decode(Read.self, from: data), !read.leftOut else { return }
        var recovered = mixes
        var allBack = true
        for mix in read.mixes {
            if let index = recovered.firstIndex(where: { $0.id == mix.id }),
               recovered[index].layers.allSatisfy({ mix.layers.contains($0) }) {
                recovered[index].layers = mix.layers
                continue
            }
            if recovered.contains(where: { Self.sameSound($0.layers, mix.layers) }) { continue }
            guard recovered.count < SoundMachinePlan.maxMixes else {
                allBack = false
                continue
            }
            var added = mix
            if recovered.contains(where: { $0.id == mix.id }) { added.id = UUID() }
            added.name = Self.freeName(for: mix.name, among: recovered)
            recovered.append(added)
        }
        if recovered != mixes {
            mixes = recovered
            changed()
        }
        if allBack { defaults.removeObject(forKey: unreadableKey) }
    }

    /// The same sounds at the same volumes and Tones, in order; layer ids aside.
    private static func sameSound(_ a: [SoundMachineLayer], _ b: [SoundMachineLayer]) -> Bool {
        a.map { [$0.source.storageName, "\($0.volume)", "\($0.tone)"] } == b.map { [$0.source.storageName, "\($0.volume)", "\($0.tone)"] }
    }

    /// `name`, or "name (2)", "name (3)" and on, whichever no mix in `mixes` has (the same
    /// rule as saving: case and accents do not make a name different).
    private static func freeName(for name: String, among mixes: [SoundMachineMix]) -> String {
        var candidate = name
        var number = 2
        while mixes.contains(where: { sameName($0.name, candidate) }) {
            candidate = "\(name) (\(number))"
            number += 1
        }
        return candidate
    }

    private static func sameName(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private func changed() {
        let snapshot = Snapshot(layers: layers, masterVolume: masterVolume, rule: rule, mixes: mixes,
                                noiseColor: noiseColor,
                                tones: Dictionary(uniqueKeysWithValues: tones.map { ($0.key.storageName, $0.value) }))
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: key) }
    }

    /// Remembers the layers to start with next time, leaving out one of the person's sounds that
    /// is no longer in the list (a slider's save arriving after a delete review).
    public func remember(layers: [SoundMachineLayer]) {
        let known = customIDs
        let layers = layers.filter { layer in layer.source.customID.map(known.contains) ?? true }
        guard !layers.isEmpty else { return }
        self.layers = Array(layers.prefix(SoundMachinePlan.maxLayers))
        for layer in self.layers { tones[layer.source] = layer.tone }
        changed()
    }

    /// The Tone `sound` last played with; 0, the sound as made, if it never has.
    public func tone(for sound: SoundMachineSound) -> Double {
        tone(for: .builtIn(sound))
    }

    public func tone(for source: SoundMachineSource) -> Double {
        tones[source] ?? 0
    }

    /// The colour the Noise tile plays next. Ignores a sound that is not a noise colour.
    public func remember(noiseColor color: SoundMachineSound) {
        guard color.isNoiseColor, color != noiseColor else { return }
        noiseColor = color
        changed()
    }

    public func remember(masterVolume: Double) {
        self.masterVolume = min(max(masterVolume, 0), 1)
        changed()
    }

    public func remember(rule: SoundMachineEndRule) {
        self.rule = rule
        changed()
    }

    // MARK: Saved mixes

    public enum SaveResult: Equatable {
        case saved(SoundMachineMix)
        /// A mix of that name exists; `replace` overwrites it.
        case nameTaken(SoundMachineMix)
        case emptyName
        case full
        case noLayers
    }

    public static func cleaned(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func mix(named name: String) -> SoundMachineMix? {
        let wanted = Self.cleaned(name)
        return mixes.first { Self.sameName($0.name, wanted) }
    }

    /// Saves `layers` under `name`, unless the name is empty or used, or there are twenty.
    public func saveMix(name: String, layers: [SoundMachineLayer]) -> SaveResult {
        let name = Self.cleaned(name)
        guard !name.isEmpty else { return .emptyName }
        guard !layers.isEmpty else { return .noLayers }
        if let existing = mix(named: name) { return .nameTaken(existing) }
        guard mixes.count < SoundMachinePlan.maxMixes else { return .full }
        let mix = SoundMachineMix(name: name, layers: Array(layers.prefix(SoundMachinePlan.maxLayers)))
        mixes.append(mix)
        changed()
        return .saved(mix)
    }

    /// Overwrites the mix `id` with `layers`, keeping its name.
    @discardableResult
    public func replaceMix(id: UUID, layers: [SoundMachineLayer]) -> SoundMachineMix? {
        guard !layers.isEmpty, let index = mixes.firstIndex(where: { $0.id == id }) else { return nil }
        mixes[index].layers = Array(layers.prefix(SoundMachinePlan.maxLayers))
        changed()
        return mixes[index]
    }

    /// Renames a mix. False when the name is empty or another mix has it.
    @discardableResult
    public func renameMix(id: UUID, to name: String) -> Bool {
        let name = Self.cleaned(name)
        guard !name.isEmpty, let index = mixes.firstIndex(where: { $0.id == id }) else { return false }
        if let other = mix(named: name), other.id != id { return false }
        mixes[index].name = name
        changed()
        return true
    }

    public func deleteMix(id: UUID) {
        mixes.removeAll { $0.id == id }
        changed()
    }

    // MARK: The person's own sounds

    public func customSound(id: UUID) -> SoundMachineCustomSound? {
        customSounds.first { $0.id == id }
    }

    public func customSound(named name: String) -> SoundMachineCustomSound? {
        let wanted = Self.cleaned(name)
        return customSounds.first { Self.sameName($0.name, wanted) }
    }

    /// Their names by id, for titles. A damaged list naming one id twice keeps the first, as
    /// `customSound(id:)` does, rather than crash.
    public var customNames: [UUID: String] {
        Dictionary(customSounds.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    public var customIDs: Set<UUID> { Set(customSounds.map(\.id)) }

    /// The file a sound plays from; nil when the store has no folder or no such sound. Only
    /// `<id>.m4a` in the folder counts, so a damaged or hand-made list can never point Delete,
    /// or the engine, at a file anywhere else.
    public func fileURL(for id: UUID) -> URL? {
        guard let customDirectory, let sound = customSound(id: id), sound.fileName == Self.fileName(for: id) else { return nil }
        return customDirectory.appendingPathComponent(sound.fileName)
    }

    static func fileName(for id: UUID) -> String { "\(id.uuidString).m4a" }

    // No sweep of files the list does not name: the store only ever removes a file when its own
    // entry is deleted. A sweep at launch emptied the folder whenever the list key was missing
    // (the Mac test host's own defaults domain, reset defaults), which loses sounds for good, to
    // save at most one file a crash left between the move and the save.

    /// Keeps a prepared file (`SoundMachineImport`) as one of the person's sounds: moves it into
    /// the folder and names it `name`, or "name (2)" when that is taken.
    public func addCustomSound(file: URL, name: String, duration: TimeInterval, origin: String? = nil) throws -> SoundMachineCustomSound {
        guard customSounds.count < SoundMachineCustomSound.limit else { throw SoundMachineImportError.full }
        guard let customDirectory else { throw SoundMachineImportError.couldNotSave("there is no folder for it") }
        let id = UUID()
        let fileName = Self.fileName(for: id)
        do {
            try FileManager.default.createDirectory(at: customDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: customDirectory.appendingPathComponent(fileName))
        } catch {
            throw SoundMachineImportError.couldNotSave(error.localizedDescription)
        }
        let sound = SoundMachineCustomSound(id: id, name: Self.freeCustomName(Self.customName(name), among: customSounds),
                                            fileName: fileName, duration: duration, origin: origin)
        customSounds.append(sound)
        customChanged()
        return sound
    }

    /// Renames one. False when the name is empty or another of theirs has it.
    @discardableResult
    public func renameCustomSound(id: UUID, to name: String) -> Bool {
        let name = String(Self.cleaned(name).prefix(SoundMachineCustomSound.longestName))
        guard !name.isEmpty, let index = customSounds.firstIndex(where: { $0.id == id }) else { return false }
        if let other = customSound(named: name), other.id != id { return false }
        customSounds[index].name = name
        customChanged()
        return true
    }

    /// Deletes one, its file, and its layer from the remembered mix and every saved mix; a mix
    /// left with nothing goes too.
    public func deleteCustomSound(id: UUID) {
        if let url = fileURL(for: id) { try? FileManager.default.removeItem(at: url) }
        customSounds.removeAll { $0.id == id }
        customChanged()
        tones[.custom(id)] = nil
        dropMissingCustomSounds(force: true)
    }

    /// Whether its file is still there.
    public func hasFile(for id: UUID) -> Bool {
        fileURL(for: id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Takes layers of sounds no longer in the list out of the remembered layers and the saved
    /// mixes. Empty remembered layers become Pink, as at first.
    private func dropMissingCustomSounds(force: Bool = false) {
        let known = customIDs
        func keeps(_ layer: SoundMachineLayer) -> Bool {
            guard case .custom(let id) = layer.source else { return true }
            return known.contains(id)
        }
        let kept = mixes.compactMap { mix -> SoundMachineMix? in
            var mix = mix
            mix.layers = mix.layers.filter(keeps)
            return mix.layers.isEmpty ? nil : mix
        }
        var remembered = layers.filter(keeps)
        if remembered.isEmpty { remembered = [SoundMachineLayer(sound: .pink)] }
        let staleTones = tones.keys.filter { if case .custom(let id) = $0 { return !known.contains(id) } else { return false } }
        guard force || kept != mixes || remembered != layers || !staleTones.isEmpty else { return }
        for key in staleTones { tones[key] = nil }
        if kept != mixes { mixes = kept }
        if remembered != layers { layers = remembered }
        changed()
    }

    private func customChanged() {
        if let data = try? JSONEncoder().encode(customSounds) { defaults.set(data, forKey: customKey) }
    }

    /// Cleaned, at most sixty characters, and "Your Sound" when nothing is left.
    static func customName(_ name: String) -> String {
        let cleaned = String(cleaned(name).prefix(SoundMachineCustomSound.longestName))
        return cleaned.isEmpty ? SoundMachineCustomSound.placeholderName : cleaned
    }

    /// `name`, or "name (2)" and on, within the sixty characters a name may have: the name is
    /// shortened to make room for the number.
    private static func freeCustomName(_ name: String, among sounds: [SoundMachineCustomSound]) -> String {
        var candidate = name
        var number = 2
        while sounds.contains(where: { sameName($0.name, candidate) }) {
            let suffix = " (\(number))"
            let base = String(name.prefix(SoundMachineCustomSound.longestName - suffix.count))
                .trimmingCharacters(in: .whitespaces)
            candidate = base + suffix
            number += 1
        }
        return candidate
    }
}
