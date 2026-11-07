import BatonPlaybackKit
import SwiftUI

/// The iPhone's Sound Machine surfaces: the sheet presented from anywhere, the
/// player's button beside the clock and the moon, and the pill above the mini player.

/// Presents the sheet from the player's button, the moon menu or the pill. One presenter per
/// sheet level, as the alarms have (`AlarmSheetPresenter`).
private struct SoundMachineSheetPresenter: ViewModifier {
    let player: SoundMachinePlayer
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .environment(\.presentSoundMachine, { showing = true })
            .sheet(isPresented: $showing) {
                SoundMachineSheet(player: player) { showing = false }
                    .presentationDetents([.fraction(0.62), .large])
                    .presentationDragIndicator(.visible)
                    .tint(.batonOrange)
            }
    }
}

private struct SoundMachinePresentationKey: EnvironmentKey {
    static var defaultValue: (@MainActor () -> Void)? { nil }
}

extension EnvironmentValues {
    var presentSoundMachine: (@MainActor () -> Void)? {
        get { self[SoundMachinePresentationKey.self] }
        set { self[SoundMachinePresentationKey.self] = newValue }
    }
}

extension View {
    func soundMachineSheetPresenter(_ player: SoundMachinePlayer) -> some View {
        modifier(SoundMachineSheetPresenter(player: player))
    }
}

/// The Sound Machine button: in the player beside the alarm clock and the moon, and in Home's
/// header beside Settings, where it is there with nothing playing.
struct SoundMachineButton<Label: View>: View {
    @Environment(\.presentSoundMachine) private var present
    var identifier = "player-sound-machine"
    @ViewBuilder var label: () -> Label

    var body: some View {
        Button { present?() } label: { label() }
            .accessibilityLabel("Sound Machine")
            .accessibilityIdentifier(identifier)
    }
}

/// The pill above the mini player while the machine plays, as wide as the alarm pills.
struct MobileSoundMachinePill: View {
    let player: SoundMachinePlayer
    @Environment(\.presentSoundMachine) private var present

    var body: some View {
        if player.isPlaying {
            SoundMachinePill(player: player, open: { present?() }, fillsWidth: true)
                .padding(.horizontal, BottomChrome.floatingInset)
                .readableWidth(620)
                .padding(.bottom, 6)
        }
    }
}
