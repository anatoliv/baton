import BatonShareKit
import BatonSubsonicKit
import SwiftUI

struct SharedMixtapeView: View {
    let invitation: ShareInvitation
    var audioSession: IncomingShareAudioSession = .unmanaged
    let pauseLibrary: () -> Void
    let playLibrary: (NavidromeSong) -> Void
    let close: () -> Void
    @State private var model = SharedMixtapeModel()
    @State private var action: Task<Void, Never>?
    @State private var emoji = "❤️"
    @State private var name = ""
    @State private var reply = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    var body: some View {
        IncomingPlayerLayout(context: model.manifest?.title ?? "Shared mixtape", title: model.metadata?.title ?? "Shared mixtape",
            artist: model.metadata?.artist, album: model.metadata?.album, accentHex: model.metadata?.accent,
            hasQueue: model.manifest != nil, close: close) {
            content
            if let message = model.message { Text(message).foregroundStyle(.secondary) }
        } details: {
            VStack(alignment: .leading, spacing: 16) {
                if let metadata = model.metadata {
                    if !metadata.from.isEmpty { Text("Shared by \(metadata.from)") }
                    if !metadata.note.isEmpty { Text(metadata.note) }
                }
                if model.state == .ready { sharingActions }
                if let browser = invitation.browserURL(fallback: SongSharing.configuredServer()) {
                    Button("Open in browser") { openURL(browser) }.accessibilityIdentifier("incomingMixtape.browser")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        } queue: { trackQueue }
        .task(id: invitation) { await model.load(invitation) }
        .onChange(of: invitation) { _, _ in action?.cancel(); action = nil }
        .onChange(of: scenePhase) { _, phase in
            action?.cancel(); action = nil
            if phase == .active { run { await model.load(invitation) } }
            else { model.clear(); name = ""; reply = "" }
        }
        .onDisappear { action?.cancel(); action = nil; model.clear(); name = ""; reply = "" }
        .alert("Use another play?", isPresented: Binding(get: { model.needsAnotherPlay }, set: { _ in })) {
            Button("Cancel", role: .cancel) { model.cancelAnotherPlay() }
            Button("Use Another Play") { run { await model.confirmAnotherPlay(pauseLibrary: pauseLibrary, audioSession: audioSession) } }
        } message: {
            Text("This track needs a new listening allowance. Starting it uses one more play from this link. Pause, resume and seeking in the current loaded track do not use another play.")
        }
        .accessibilityIdentifier("incomingMixtape.sheet")
    }
    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading: ProgressView("Opening mixtape…")
        case .pending: Text("This mixtape is still arriving."); retry
        case let .failed(failure):
            Text(SharedMixtapeModel.failureText(failure)).accessibilityIdentifier("incomingMixtape.failure")
            if failure == .network || failure == .unavailable { retry }
        case .ready:
            IncomingPlayerTimeline(position: model.position, duration: model.duration > 0 ? model.duration : Double(model.metadata?.durationSeconds ?? 0),
                canSeek: model.duration > 0, identifier: "incomingMixtape", seek: model.seek)
            IncomingPlayerTransport(isPlaying: model.isPlaying, busy: model.busy, disabled: model.needsAnotherPlay,
                identifier: "incomingMixtape",
                previous: { run { await model.select(model.selectedIndex - 1, pauseLibrary: pauseLibrary, audioSession: audioSession) } },
                next: { run { await model.select(model.selectedIndex + 1, pauseLibrary: pauseLibrary, audioSession: audioSession) } },
                canPrevious: model.selectedIndex > 0, canNext: model.selectedIndex + 1 < (model.manifest?.tracks.count ?? 0)) {
                    run { await model.togglePlayback(pauseLibrary: pauseLibrary, audioSession: audioSession) }
                }
        }
    }
    @ViewBuilder private var trackQueue: some View {
        if let manifest = model.manifest {
            VStack(spacing: 0) {
                ForEach(Array(manifest.tracks.enumerated()), id: \.element.id) { index, track in
                    Button {
                        run { await model.select(index, pauseLibrary: pauseLibrary, audioSession: audioSession) }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: index == model.selectedIndex ? (model.isPlaying ? "speaker.wave.2.fill" : "music.note.list") : "music.note")
                                .frame(width: 28).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(DisplayName.title(track.metadata.title)).lineLimit(2)
                                if let artist = DisplayName.artist(track.metadata.artist) {
                                    Text(artist).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(PlayerClock.text(Double(track.metadata.durationSeconds)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .accessibilityValue(index == model.selectedIndex ? (model.isPlaying ? "Playing" : "Selected") : "")
                    .accessibilityAddTraits(index == model.selectedIndex ? .isSelected : [])
                    .accessibilityIdentifier("incomingMixtape.track.\(index)")
                    if index + 1 < manifest.tracks.count { Divider() }
                }
            }
        }
    }
    @ViewBuilder private var sharingActions: some View {
            Button(model.finding ? "Searching your library…" : "Find this track in my library") { run { await model.findInLibrary() } }
                .disabled(model.finding).accessibilityIdentifier("incomingMixtape.find")
            if let result = model.libraryResult {
                if !result.complete { Text("These results cover part of your library. An exact recording may still be elsewhere.").foregroundStyle(.secondary) }
                if result.complete && result.songs.isEmpty { Text("No matching track was found in your library.") }
                if result.songs.count > 1 { Text("Choose your copy of this track:") }
                ForEach(result.songs) { song in
                    Button {
                        action?.cancel(); model.clear(); playLibrary(song); close()
                    } label: {
                        VStack(alignment: .leading) {
                            Text("Play \(song.title) from my library")
                            Text([song.album, song.suffix, song.bitRate.map { "\($0) kbps" }, song.duration.map { "\($0) seconds" }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if model.reactionSent { Text("Sent. Thank you!").accessibilityIdentifier("incomingMixtape.sent") }
            else if model.canReact {
                IncomingReactionForm(emoji: $emoji, name: $name, reply: $reply, busy: model.busy) {
                    run { await model.react(emoji: emoji, name: name, reply: reply) }
                }
            } else { Text("Listen for 30 seconds, or to the end of a track, to send a reaction.").font(.caption).foregroundStyle(.secondary) }
    }
    private var retry: some View { Button("Try again") { run { await model.load(invitation) } } }
    private func run(_ operation: @escaping @MainActor () async -> Void) { action?.cancel(); action = Task { await operation() } }
}

/// Both platform presenters retain their existing scene/window ownership fence.
struct IncomingSharedContent: View {
    let invitation: ShareInvitation
    var audioSession: IncomingShareAudioSession = .unmanaged
    let pauseLibrary: () -> Void
    let playLibrary: (NavidromeSong) -> Void
    let close: () -> Void
    var body: some View {
        if invitation.kind == .mixtape {
            SharedMixtapeView(invitation: invitation, audioSession: audioSession, pauseLibrary: pauseLibrary, playLibrary: playLibrary, close: close)
        } else {
            SharedWithYouView(invitation: invitation, audioSession: audioSession, pauseLibrary: pauseLibrary, playLibrary: playLibrary, close: close)
        }
    }
}
