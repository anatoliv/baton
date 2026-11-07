import AppKit
import CoreAudio
import BatonPlaybackKit
import SwiftUI

/// The Mac's Sound Machine: the shared player with its
/// engine, the alarms it gives way to, a stop when the Mac sleeps, and the player-bar button.
@MainActor
enum MacSoundMachine {
    static let windowID = "baton-sound-machine"

    /// The device the output picker last chose (nil: the system default), for an engine made
    /// after the choice.
    static var outputDevice: AudioDeviceID?

    /// The output picker's choice, applied to the machine's engine if it has one.
    static func route(_ player: SoundMachinePlayer, to device: AudioDeviceID?) {
        outputDevice = device
        (player.output as? SoundMachineEngine)?.setOutputDevice(device)
    }

    /// Wires `player` once at launch. Its engine is made on the first start, never in the test host.
    static func start(_ player: SoundMachinePlayer, alarms: AlarmStore, music: StreamingPlaybackController) {
        player.bundledSounds = SoundMachineEngine.availableSounds(in: SoundMachineEngine.bundledAssets)
        #if DEBUG
        // A probe's output, chosen at launch: `BATON_DEBUG_SOUND_MACHINE_OUTPUT=<device name>`
        // (scripts/probe-sound-machine.sh sends it to a virtual device, so a check never plays
        // out loud). A start fails, rather than fall back to the speakers, when no device has
        // that name or the engine did not land on it. Environment only, DEBUG only.
        let probeName = ProcessInfo.processInfo.environment["BATON_DEBUG_SOUND_MACHINE_OUTPUT"]
        let probeDevice = probeName.flatMap { name in AudioOutputDevices.outputs().first { $0.name == name }?.id }
        if let probeDevice { outputDevice = probeDevice }
        #endif
        player.makeOutput = { [weak player] in
            #if DEBUG
            if probeName != nil && probeDevice == nil { throw CocoaError(.featureUnsupported) }
            #endif
            let engine = try SoundMachineEngine()
            engine.onRestart = { player?.outputDidRestart() }
            if let device = outputDevice { engine.setOutputDevice(device) }
            #if DEBUG
            if let probeDevice, engine.outputDeviceID != probeDevice { throw CocoaError(.featureUnsupported) }
            #endif
            return engine
        }
        player.nextAlarm = { [weak alarms] now in
            guard let alarms else { return nil }
            let calendar = alarms.calendar()
            return alarms.alarms.compactMap { $0.nextFire(after: now, calendar: calendar) }.min()
        }
        player.nextAlarmOrTimer = { [weak alarms] now in alarms?.nextDue(after: now) }
        // Now Playing and the media keys show and stop it while the queue is quiet.
        player.didChange = { [weak player, weak music] in
            guard let player, let music else { return }
            music.nowPlayingStandIn = player.isPlaying
                ? .init(title: player.title, subtitle: "Sound Machine", startedAt: player.startedAt ?? Date(),
                        endsAt: player.endsAt, stop: { [weak player] in player?.stop() })
                : nil
        }
        // Stops when the Mac sleeps and stays stopped on wake (spec, Mac). There is no time to
        // fade before the system sleeps, so it stops at once.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak player] _ in
            MainActor.assumeIsolated { player?.stopNow() }
        }
    }
}

/// The player bar's Sound Machine button, beside the clock and the moon: the sheet as a
/// popover, and the pill beside it while it plays.
struct MacSoundMachineButton: View {
    @Environment(MusicModel.self) private var model
    var font: Font = .body
    var tint: Color = .secondary
    var showsPill = true
    @State private var showsSheet = false
    @Environment(\.colorScheme) private var anchorScheme

    var body: some View {
        let player = model.soundMachine
        HStack(spacing: 6) {
            if showsPill {
                SoundMachinePill(player: player, open: { showsSheet = true }, compact: true)
            }
            Button {
                showsSheet = true
            } label: {
                Image(systemName: player.isPlaying ? "waveform.circle.fill" : "waveform.circle")
                    .font(font)
                    .foregroundStyle(player.isPlaying ? Color.accentColor : tint)
            }
            .buttonStyle(.plain)
            .help("Sound Machine")
            .accessibilityLabel("Sound Machine")
            .accessibilityIdentifier("player-sound-machine")
        }
        .popover(isPresented: $showsSheet, arrowEdge: .top) {
            SoundMachineSheet(player: player) { showsSheet = false }
                .scrollContentBackground(.hidden)
                .frame(width: 400, height: 600)
                .background(anchorScheme == .dark ? Color(white: 0.13) : Color(white: 0.96))
                .tint(.batonOrange)
                .foregroundStyle(Color.primary)
                .environment(\.colorScheme, anchorScheme)
                .preferredColorScheme(anchorScheme)
        }
    }
}

/// The small window the menus open, since a menu cannot anchor a popover.
struct MacSoundMachineWindow: View {
    @Environment(MusicModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        SoundMachineSheet(player: model.soundMachine) { dismissWindow(id: MacSoundMachine.windowID) }
            .frame(minWidth: 400, idealWidth: 420, minHeight: 560, idealHeight: 640)
    }
}

/// The menus' section, with "Sound Machine…" opening the window.
struct MacSoundMachineMenuItems: View {
    let model: MusicModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        SoundMachineMenuItems(player: model.soundMachine, open: {
            openWindow(id: MacSoundMachine.windowID)
            NSApp.activate(ignoringOtherApps: true)
        }, titleCase: true)
    }
}
