import BatonPlaybackKit
import BatonSubsonicModels
import SwiftUI
import UniformTypeIdentifiers

/// Add a track from a file or a link (`specs/add-music.md`), on the Mac and the
/// iPhone alike. The flow itself (`LibraryImportFlow`, in BatonPlaybackKit) decides everything;
/// this draws its steps: source, review, destination, progress, done.
struct AddMusicSheet: View {
    @State private var flow: LibraryImportFlow
    private let initialFile: URL?
    private let onPlay: (NavidromeSong) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingPicker = false
    @State private var linkText = ""
    @State private var trackText = ""
    /// The work in flight (reading, downloading, sending, waiting for the scan). Kept so closing
    /// the sheet, by Cancel, a swipe or Esc, stops it, and the staged copy is removed only once
    /// nothing is reading it any more.
    @State private var work: Task<Void, Never>?
    @State private var openedInitialFile = false

    init(flow: LibraryImportFlow, initialFile: URL? = nil, onPlay: @escaping (NavidromeSong) -> Void) {
        _flow = State(initialValue: flow)
        self.initialFile = initialFile
        self.onPlay = onPlay
    }

    /// The file types the picker offers and a drop accepts.
    static let audioTypes: [UTType] = [.mp3, .mpeg4Audio, .aiff, .wav, .audio]
        + ["flac", "ogg", "oga", "opus", "aac", "m4a"].compactMap { UTType(filenameExtension: $0) }

    /// Whether a dropped or opened file is one this sheet takes, by its extension.
    static func isAudioFile(_ url: URL) -> Bool {
        url.isFileURL && LibraryImportContract.Format(fileExtension: url.pathExtension) != nil
    }

    #if os(macOS)
    static let deviceName = "this Mac"
    #else
    static let deviceName = "this iPhone"
    #endif

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Add Music")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isFinished ? "Done" : "Cancel") {
                            stopWork()
                            dismiss()
                        }
                        .accessibilityIdentifier("add-music-close")
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 600)
        #endif
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: Self.audioTypes) { result in
            if case let .success(url) = result { run { await flow.open(file: url) } }
        }
        .task { await flow.refreshServer() }
        .onAppear {
            guard !openedInitialFile, let initialFile else { return }
            openedInitialFile = true
            run { await flow.open(file: initialFile) }
        }
        .onDisappear { stopWork() }
        .onChange(of: flow.track) { _, value in trackText = value.map(String.init) ?? "" }
    }

    /// Run one step of the flow, keeping its handle.
    private func run(_ operation: @escaping @MainActor () async -> Void) {
        work?.cancel()
        work = Task { await operation() }
    }

    /// Cancel what is running, then remove the staged copies once it has stopped reading them.
    private func stopWork() {
        let running = work
        work = nil
        running?.cancel()
        let flow = self.flow
        Task {
            await running?.value
            flow.discardWork()
        }
    }

    private var isFinished: Bool {
        if case .done = flow.step { return true }
        return false
    }

    @ViewBuilder
    private var content: some View {
        switch flow.step {
        case .source: sourceStep
        case let .fetching(fraction): progress(fraction.map { "Downloading… \(Int($0 * 100))%" } ?? "Downloading…", value: fraction)
        case .inspecting: progress("Reading the file…", value: nil)
        case .review: reviewStep
        case let .working(phase): workingStep(phase)
        case let .done(outcome): doneStep(outcome)
        case let .failed(message): failedStep(message)
        }
    }

    // MARK: - Source

    private var sourceStep: some View {
        Form {
            Section {
                Button {
                    #if DEBUG && os(iOS)
                    // The system picker runs out of process; a UI test names a bundled track in
                    // `uitestPickedAudioResource` and everything after the pick is the real path.
                    if let picked = Self.uitestPickedAudio() { run { await flow.open(file: picked) }; return }
                    #endif
                    showingPicker = true
                } label: {
                    Label("From Files", systemImage: "doc.badge.plus")
                }
                .accessibilityIdentifier("add-music-from-files")
            } footer: {
                Text("MP3, M4A, AAC, FLAC, Ogg, WAV or AIFF.")
            }
            Section {
                // A prompt, not the title: the title is the field's label on the Mac, where it rendered in
                // the accent colour and read as a link already filled in.
                TextField("Link", text: $linkText, prompt: Text("https://example.com/track.mp3"))
                    #if os(iOS)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("add-music-link")
                    .onSubmit { fetchLink() }
                Button("Fetch Link") { fetchLink() }
                    .disabled(LibraryImportDownload.isLink(linkText) == nil)
                    .accessibilityIdentifier("add-music-fetch-link")
            } header: {
                Text("From a Link")
            } footer: {
                Text("A direct link to an audio file. Web pages, YouTube and streaming sites don't work.")
            }
            Section {
                serverLine
            }
        }
        .formStyle(.grouped)
    }

    private func fetchLink() {
        guard LibraryImportDownload.isLink(linkText) != nil else { return }
        let text = linkText
        run { await flow.open(link: text) }
    }

    @ViewBuilder
    private var serverLine: some View {
        switch flow.server {
        case .unknown, .checking:
            Label("Checking your Baton server…", systemImage: "server.rack").foregroundStyle(.secondary)
        case .available:
            Label("Your Baton server can add tracks to your library.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case let .unavailable(reason):
            Label(reason, systemImage: "info.circle").foregroundStyle(.secondary)
                .accessibilityIdentifier("add-music-server-reason")
        }
    }

    // MARK: - Review

    @ViewBuilder
    private var reviewStep: some View {
        if let candidate = flow.candidate {
            Form {
                Section("Track") {
                    TextField("Title", text: $flow.title).accessibilityIdentifier("add-music-title")
                    TextField("Artist", text: $flow.artist).accessibilityIdentifier("add-music-artist")
                    TextField("Album", text: $flow.album).accessibilityIdentifier("add-music-album")
                    TextField("Track number", text: $trackText)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .onChange(of: trackText) { _, text in flow.track = Int(text.filter(\.isNumber)).flatMap { $0 > 0 ? $0 : nil } }
                }
                Section("File") {
                    LabeledContent("Name", value: candidate.originalName)
                    LabeledContent("Format", value: candidate.format.displayName)
                    LabeledContent("Size", value: LibraryImportFlow.sizeText(candidate.sizeBytes))
                    LabeledContent("Length", value: LibraryImportFlow.durationText(candidate.durationSeconds))
                        .accessibilityIdentifier("add-music-length")
                }
                Section("Add it to") {
                    destinationRow(.library, title: "My library",
                                   detail: flow.plannedLibraryPath.map { "Saved on your Baton server as \($0)" } ?? flow.server.reason ?? "Checking your Baton server…",
                                   enabled: flow.server.isAvailable, identifier: "add-music-destination-library")
                    destinationRow(.device, title: "Keep on \(Self.deviceName)",
                                   detail: flow.deviceUnavailableReason ?? AddedMusicStore.deviceOnlyNote,
                                   enabled: flow.deviceUnavailableReason == nil, identifier: "add-music-destination-device")
                }
                Section {
                    Button(flow.destination == .library ? "Add to Library" : "Keep on \(Self.deviceName.capitalizedFirst)") {
                        run { await flow.start() }
                    }
                    .disabled(!flow.canStart)
                    .accessibilityIdentifier("add-music-start")
                    Button("Choose Another File", role: .cancel) { flow.reset() }
                }
            }
            .formStyle(.grouped)
            .onAppear { trackText = flow.track.map(String.init) ?? "" }
        }
    }

    private func destinationRow(_ destination: LibraryImportFlow.Destination, title: String, detail: String,
                                enabled: Bool, identifier: String) -> some View {
        Button {
            flow.destination = destination
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: flow.destination == destination ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(enabled ? .primary : .secondary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(flow.destination == destination ? .isSelected : [])
    }

    // MARK: - Progress, done, failed

    private func workingStep(_ phase: LibraryImportFlow.Phase) -> some View {
        switch phase {
        case .checking: progress("Checking your Baton server…", value: nil)
        case let .uploading(fraction): progress("Sending to your Baton server… \(Int(fraction * 100))%", value: fraction)
        case .scanning: progress("Asking your music server to scan…", value: nil)
        case .finding: progress("Looking for the track in your library…", value: nil)
        case .keeping: progress("Keeping it on \(Self.deviceName)…", value: nil)
        }
    }

    private func progress(_ label: String, value: Double?) -> some View {
        VStack(spacing: 14) {
            if let value { ProgressView(value: value).frame(maxWidth: 280) } else { ProgressView().controlSize(.large) }
            Text(label).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .accessibilityIdentifier("add-music-progress")
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func doneStep(_ outcome: LibraryImportFlow.Outcome) -> some View {
        switch outcome {
        case let .inLibrary(song, path):
            finished(symbol: "checkmark.circle.fill", title: "Added to your library",
                     message: "“\(song.title)” is in your library, saved as \(path).", song: song)
        case let .savedNotListed(_, message):
            finished(symbol: "clock.badge.checkmark", title: "Saved", message: message, song: nil)
        case let .onDevice(item):
            finished(symbol: "checkmark.circle.fill", title: "Kept on \(Self.deviceName)",
                     message: "“\(item.track.title)” plays from \(Self.deviceName). \(AddedMusicStore.deviceOnlyNote)",
                     song: item.asSong)
        }
    }

    private func finished(symbol: String, title: String, message: String, song: NavidromeSong?) -> some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(Color.accentColor)
            Text(title).font(.title2.weight(.semibold)).accessibilityIdentifier("add-music-done-title")
            Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("add-music-done-message")
            if let song {
                Button {
                    onPlay(song)
                    dismiss()
                } label: {
                    Label("Play", systemImage: "play.fill").frame(minWidth: 140)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("add-music-play")
            }
            Button("Add Another") { flow.reset() }.accessibilityIdentifier("add-music-another")
        }
        .padding(24)
        .frame(maxWidth: 460, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }

    private func failedStep(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
            Text(message).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("add-music-error")
            HStack {
                if flow.candidate != nil { Button("Back") { flow.backToReview() } }
                Button("Start Over") { flow.reset() }
            }
        }
        .padding(24)
        .frame(maxWidth: 460, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
    }

    #if DEBUG && os(iOS)
    /// DEBUG only: a bundled track, copied under a name that carries an artist, standing in for
    /// the system picker in a UI test. Environment, never launch arguments.
    static func uitestPickedAudio(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let resource = environment["uitestPickedAudioResource"], !resource.isEmpty,
              let bundled = Bundle.main.url(forResource: resource, withExtension: "m4a") else { return nil }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("Kimiko Ishizaka - Picked Variation.m4a")
        try? FileManager.default.removeItem(at: copy)
        return (try? FileManager.default.copyItem(at: bundled, to: copy)) != nil ? copy : nil
    }
    #endif
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
