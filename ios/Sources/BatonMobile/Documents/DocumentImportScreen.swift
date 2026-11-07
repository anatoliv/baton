import AVFoundation
import BatonDocuments
import BatonSubsonicKit
import SwiftUI

/// What Baton found in a file or a link, before anything is made from it (M5.2), and the one
/// button that sends it to the home server. The Mac's import sheet in a phone's idiom.
///
/// Everything the import knows is shown: title and author, the chapters, what was set aside,
/// every warning, and what the book will cost in time and space. The phone has one renderer,
/// the home server, so with none set up the screen says so plainly instead of offering a button
/// that would fail.
struct DocumentImportScreen: View {
    let url: URL
    let model: MobileModel
    /// Which offer of a document this screen shows (`MobileModel.importGeneration`).
    let generation: Int
    let onDone: () -> Void

    private enum Phase {
        case reading
        case failed(String)
        case ready(ImportedDocument, voice: String)
    }

    @State private var phase = Phase.reading
    @State private var submitting = false
    /// The book's own cover (an EPUB's), read with the file and kept once the book is sent.
    @State private var bookCover: Data?
    @State private var homeServer: Bool?   // nil until asked
    /// What the home server said, for what to offer instead when it cannot make the book.
    @State private var availability: HomeServerBooks.Availability?
    @State private var preview: AVAudioPlayer?
    /// The voice whose preview is playing.
    @State private var previewing: String?
    /// The narrators to choose from, when the home server lists its voices; nil
    /// shows the configured default alone, as before.
    @State private var narrators: VoiceSuggestion?
    @State private var chosen: String?
    /// Every voice the home server offers, under All voices; nil when it did not
    /// list them, with why in `voicesProblem`.
    @State private var allVoices: [String]?
    @State private var voicesProblem: String?
    @State private var voicesLoading = true
    /// Voice the dialogue: the switch as last left on this iPhone, and the cast.
    @State private var cast = MobileCastModel(MobileCast.remembered(), remembers: true)

    private var readyDocument: ImportedDocument? {
        if case let .ready(document, _) = phase { return document }
        return nil
    }

    /// Asks for the narrator choice once the book is read and the home server makes books.
    private var narratorKey: String? {
        guard homeServer == true, case let .ready(document, _) = phase else { return nil }
        return document.sourceSHA256
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .reading:
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Reading \(MobileDocuments.isWebLink(url) ? (url.host ?? url.absoluteString) : url.lastPathComponent)…")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    ContentUnavailableView(message, systemImage: "exclamationmark.triangle")
                case let .ready(document, voice):
                    details(document, voice: voice)
                }
            }
            .navigationTitle("Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        ImportLifecycleTrace.record(.cancelTapped, generation: generation)
                        onDone()
                    }
                }
            }
        }
        .castEditor(cast, document: readyDocument, narrator: chosen ?? readyDocument.map { DocumentVoices.languageDefault(for: $0) } ?? "",
                    voices: allVoices, model: model)
        .task { await read() }
        .task {
            let answer = await model.books.availability()
            availability = answer
            homeServer = answer == .available
        }
        .task(id: narratorKey) {
            guard narratorKey != nil, case let .ready(document, voice) = phase else { return }
            voicesLoading = true
            let listing = await model.books.voiceListing()
            allVoices = listing.voices
            voicesProblem = listing.problem
            let found = await MobileDocuments.narratorChoice(for: document, available: listing.voices ?? [])
            narrators = found
            chosen = rememberedVoice(document) ?? found?.primary ?? voice
            voicesLoading = false
        }
        .onAppear { ImportLifecycleTrace.record(.screenAppeared, generation: generation) }
        .onDisappear {
            ImportLifecycleTrace.record(.screenDisappeared, generation: generation)
            preview?.stop()
        }
        .interactiveDismissDisabled(submitting)
    }

    @ViewBuilder
    private func details(_ document: ImportedDocument, voice: String) -> some View {
        let estimate = ListeningEstimate(document)
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(document.title).font(.title3.weight(.semibold))
                    if let author = document.author { Text("by \(author)").foregroundStyle(.secondary) }
                    Text(Self.estimateLine(estimate))
                        .font(.callout).padding(.top, 4)
                }
                .accessibilityElement(children: .combine)
            }

            Section(document.chapters.count == 1 ? "1 chapter" : "\(document.chapters.count) chapters") {
                ForEach(document.chapters, id: \.index) { chapter in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(chapter.index + 1)").monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .trailing)
                        Text(chapter.title).lineLimit(2)
                    }
                }
            }

            if !document.frontMatter.isEmpty {
                Section("Set aside from the reading") {
                    ForEach(document.frontMatter, id: \.self) { Text($0).font(.footnote).lineLimit(3) }
                }
            }

            if !document.warnings.isEmpty {
                Section {
                    ForEach(Array(document.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(Self.text(for: warning), systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                    }
                }
            }

            if homeServer == true {
                let remembered = rememberedVoice(document)
                let suggestion = narrators.map { [$0.primary] + $0.alternates } ?? [voice]
                VoicePicker(suggested: VoiceDirectory.suggested(suggestion, remembered: remembered, available: allVoices),
                            all: allVoices, loading: voicesLoading, unavailable: voicesProblem,
                            chosen: $chosen, playing: previewing, title: "Narrator",
                            footer: allVoices == nil ? nil : "Voices your Baton server offers. Tap one to choose it.",
                            tag: { $0 == remembered ? "last used" : nil },
                            detail: { $0 == (narrators?.primary ?? voice) ? "The default voice for the book's language." : nil },
                            onPreview: { option in Task { await playPreview(document, voice: option) } })
                MobileCastSection(cast: cast, document: document, narrator: chosen ?? voice, model: model)
            } else {
                Section("Narrator") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(VoiceDirectory.entry(voice).label)
                        Text("The default voice for the book's language.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                switch homeServer {
                case nil:
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Asking your Baton server…") }
                        .foregroundStyle(.secondary)
                case .some(true):
                    Button {
                        submit(document, voice: chosen ?? voice)
                    } label: {
                        HStack {
                            Spacer()
                            if submitting { ProgressView().controlSize(.small).padding(.trailing, 6) }
                            Text("Make Audiobook").fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(submitting || cast.choice.holdsTheBook)
                    .accessibilityIdentifier("make-audiobook")
                case .some(false):
                    // Send to my Mac, or AirDrop to it.
                    SendToMacSection(offer: ImportOffer(availability), source: url, title: document.title,
                                     problem: model.books.problem, model: model, onDone: onDone)
                }
            } footer: {
                if homeServer == true {
                    // A Baton server with the push key tells the phone at once; one without
                    // it is heard when iOS next lets Baton check or Baton opens. Promise no timing on the
                    // phone, only that the notice comes.
                    Text("Your Baton server makes it, so you can leave this screen. Chapter 1 takes a minute or two on the server, then shows up in Books, and Baton tells you when it's ready.")
                }
            }
        }
    }

    private func read() async {
        ImportLifecycleTrace.record(.readStarted, generation: generation)
        do {
            let document = MobileDocuments.isWebLink(url)
                ? try await MobileDocuments.importDocument(fromWeb: url)
                : try await MobileDocuments.importDocument(at: url)
            if !MobileDocuments.isWebLink(url) {
                let file = url
                bookCover = await Task.detached(priority: .utility) { BookCovers.bookCover(ofFileAt: file) }.value
            }
            phase = .ready(document, voice: DocumentVoices.languageDefault(for: document))
            ImportLifecycleTrace.record(Task.isCancelled ? .readCancelled : .readReady, generation: generation)
        } catch let failure as DocumentImporter.Failure {
            ImportLifecycleTrace.record(Task.isCancelled ? .readCancelled : .readFailed, generation: generation)
            phase = .failed(failure.description)
        } catch {
            ImportLifecycleTrace.record(Task.isCancelled ? .readCancelled : .readFailed, generation: generation)
            let what = MobileDocuments.isWebLink(url) ? "link" : "file"
            phase = .failed("The \(what) could not be read: \(error.localizedDescription)")
        }
    }

    private func submit(_ document: ImportedDocument, voice: String) {
        submitting = true
        preview?.stop()
        VoiceChoiceMemory(defaults: BatonStorage.defaults).remember(voice, language: document.language)
        // The chosen narrator goes in the book's voice plan, as the Mac's home-server submission
        // carries its narrator. The phone has no model suggestion yet, so no tone to
        // style a Chatterbox narrator with; the shared plan carries one the day it does (M8.7).
        // A checked cast travels in the book: each line's speaker and the plan's characters,
        // which the Baton server reads each line by.
        let book = DialogueCastFlow.book(document, plan: .forBook(narrator: voice, suggestion: narrators), choice: cast.choice)
        // Before the upload: a tapped "Chapter 1 is ready" for this book closes the screen even
        // if the server's answer never reaches the phone.
        model.importSending(generation: generation, jobID: BookJob.id(for: book))
        Task {
            do {
                try await model.books.submit(book)
                model.importSent(generation: generation)
                model.covers.adoptBookCover(bookCover, documentID: book.documentID)
                MobileDocuments.scheduleRefresh()
                // After the book is on its way: a permission prompt must never stand between
                // Make Audiobook and the home server. Asked only once the Baton server has
                // accepted this phone's token, so only when it can push "Chapter 1 is ready"
                // (O2, specs/self-hosted-services-gating.md); otherwise the book arrives with
                // the next refresh, and nothing is asked.
                await BookPushRegistration.shared.bookSent()
                await BookPushRegistration.shared.activate()
                // Keep asking while the home server makes chapter 1, whether or not Clippings is
                // on screen: the row should move from "Waiting" to "Making" to ready by itself.
                model.books.watchIfNeeded { }
                ImportLifecycleTrace.record(.submissionCompleted, generation: generation)
                onDone()
            } catch {
                phase = .failed("The book could not be started: \(error.localizedDescription)")
                submitting = false
            }
        }
    }

    /// The narrator last chosen on this phone for a book in this one's language, when the home
    /// server offers it.
    private func rememberedVoice(_ document: ImportedDocument) -> String? {
        guard let last = VoiceChoiceMemory(defaults: BatonStorage.defaults).last(language: document.language),
              allVoices?.contains(last) == true else { return nil }
        return last
    }

    /// A few seconds of the book's own opening in this voice, made by the home server. Pressing
    /// the playing voice again stops it; pressing another switches to it.
    private func playPreview(_ document: ImportedDocument, voice: String) async {
        let wasPlaying = previewing
        preview?.stop()
        previewing = nil
        if wasPlaying == voice { return }
        guard let client = model.gatewayBookClient() else { return }
        let opening = document.chapters.first?.paragraphs.first.map { String($0.prefix(160)) } ?? document.title
        do {
            let wav = try await client.preview(text: opening, voice: voice)
            let player = try AVAudioPlayer(data: wav)
            preview = player
            previewing = voice
            player.play()
            try? await Task.sleep(for: .seconds(player.duration))
            if previewing == voice, preview === player { previewing = nil }
        } catch {
            if previewing == voice { previewing = nil }
        }
    }

    /// "About 1 h 11 m of audio. About 25 MB." A short text's estimate is "under a minute", which
    /// takes no "About" in front of it.
    static func estimateLine(_ estimate: ListeningEstimate) -> String {
        let length = estimate.durationText.lowercased().hasPrefix("under")
            ? estimate.durationText.prefix(1).uppercased() + estimate.durationText.dropFirst()
            : "About \(estimate.durationText)"
        return "\(length) of audio. About \(estimate.sizeText)."
    }

    /// "bf_emma on Kokoro".
    static func voiceLabel(_ spec: String) -> String {
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return spec }
        return "\(parts[1]) on \(parts[0].prefix(1).uppercased() + parts[0].dropFirst())"
    }

    static func text(for warning: ImportWarning) -> String { warning.listenerText }
}
