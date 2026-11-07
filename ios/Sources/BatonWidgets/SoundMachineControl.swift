import AppIntents
import SwiftUI
import WidgetKit

/// The Sound Machine's switch in Control Center: on starts the last mix for
/// the last duration, off fades it out. Its state is the app group's flag the app writes.
struct SoundMachineControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SoundMachineControlState.kind, provider: Provider()) { isOn in
            ControlWidgetToggle("Sound Machine", isOn: isOn, action: ToggleSoundMachineIntent()) { on in
                Label(on ? "On" : "Off", systemImage: on ? "waveform.circle.fill" : "waveform.circle")
            }
            .tint(.orange)
        }
        .displayName("Sound Machine")
        .description("Starts Baton's last sound, or stops it.")
    }

    struct Provider: ControlValueProvider {
        var previewValue: Bool { false }
        func currentValue() async throws -> Bool { SoundMachineControlState.isPlaying }
    }
}
