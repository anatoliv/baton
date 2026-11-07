import AppIntents
import Foundation
import WidgetKit

/// The Sound Machine from Siri, Shortcuts, the Action button and Control Center
/// In a file both the app and the widget extension
/// compile, as the transport intents are: the control needs the intent type in the widget
/// process, and the intent runs in the app, through `SoundMachineIntentHandler`, which the app
/// fills in at launch.
@MainActor
public enum SoundMachineIntentHandler {
    /// Starts `sound` (a `SoundMachineSound` raw value; nil for the remembered mix) for
    /// `minutes` (nil for the remembered duration). Returns what to say.
    public static var start: ((_ sound: String?, _ minutes: Int?) -> String)?
    public static var stop: (() -> Void)?
}

/// The sounds, for Siri and Shortcuts. The raw values are `SoundMachineSound`'s; the widget
/// cannot see that type, so they are repeated here. It cannot see which loops this build bundles
/// either, so the recording-only sounds are always listed and the app's handler answers when
/// one is missing.
public enum SoundMachineSoundOption: String, AppEnum {
    case white, pink, brown, fan, hairdryer, dryer, rain, tent, thunder, ocean, lake, cave, underwater, stream
    case waterfall, shower, fireplace, forest, frogs, crickets, summernight, wind, snowstorm, chimes, clock, purr
    case train, intercity, airplane

    public static let typeDisplayRepresentation: TypeDisplayRepresentation = "Sound"
    public static let caseDisplayRepresentations: [SoundMachineSoundOption: DisplayRepresentation] = [
        .white: "White noise", .pink: "Pink noise", .brown: "Brown noise", .fan: "Fan",
        .rain: "Rain", .thunder: "Thunder", .ocean: "Ocean", .stream: "Stream", .waterfall: "Waterfall",
        .fireplace: "Fireplace", .crickets: "Crickets", .wind: "Wind", .train: "Train",
        .dryer: "Dryer", .tent: "Rain on a tent", .forest: "Forest", .frogs: "Frogs", .purr: "Cat purring",
        .intercity: "Intercity train", .airplane: "Airplane cabin",
        .hairdryer: "Hair dryer", .lake: "Lake shore", .cave: "Sea cave", .underwater: "Underwater",
        .shower: "Shower", .summernight: "Summer night", .snowstorm: "Snowstorm", .chimes: "Wind chimes",
        .clock: "Clock ticking",
    ]
}

public struct StartSoundMachineIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Start Sound Machine"
    public static let description = IntentDescription("Plays a steady sound in Baton for a while, or the last mix for the last duration.")

    @Parameter(title: "Sound")
    public var sound: SoundMachineSoundOption?

    @Parameter(title: "Minutes", inclusiveRange: (1, 1440))
    public var minutes: Int?

    public init() {}

    public init(sound: SoundMachineSoundOption?, minutes: Int?) {
        self.sound = sound
        self.minutes = minutes
    }

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let start = SoundMachineIntentHandler.start else {
            return .result(dialog: "Baton isn't ready yet.")
        }
        return .result(dialog: "\(start(sound?.rawValue, minutes))")
    }
}

public struct StopSoundMachineIntent: AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Stop Sound Machine"
    public static let description = IntentDescription("Fades out Baton's Sound Machine.")
    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        SoundMachineIntentHandler.stop?()
        return .result()
    }
}

/// Control Center's switch: on starts the last mix for the last duration, off stops it.
public struct ToggleSoundMachineIntent: SetValueIntent, AudioPlaybackIntent {
    public static let title: LocalizedStringResource = "Sound Machine"
    public static let description = IntentDescription("Turns Baton's Sound Machine on or off.")

    @Parameter(title: "On")
    public var value: Bool

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        if value {
            _ = SoundMachineIntentHandler.start?(nil, nil)
        } else {
            SoundMachineIntentHandler.stop?()
        }
        return .result()
    }
}

/// Whether the machine plays, where the Control Center switch can read it: the app group's
/// defaults, written by the app on every start and stop.
public enum SoundMachineControlState {
    public static let kind = "io.tonebox.baton.soundMachine"
    private static let key = "baton.soundMachine.playing"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: "group.io.tonebox.baton") }

    public static var isPlaying: Bool { defaults?.bool(forKey: key) ?? false }

    /// Records the state and asks Control Center to redraw the switch, when it changed.
    public static func publish(isPlaying: Bool) {
        guard isPlaying != self.isPlaying else { return }
        defaults?.set(isPlaying, forKey: key)
        ControlCenter.shared.reloadControls(ofKind: kind)
    }
}
