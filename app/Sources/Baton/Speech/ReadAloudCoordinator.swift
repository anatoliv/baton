import AppKit
import BatonAgentKit
import BatonPlaybackKit
import BatonSpeech
import BatonSubsonicKit
import Foundation
import NaturalLanguage
import Observation
import OSLog
import UniformTypeIdentifiers

/// Turns a captured selection into speech: prepare, synthesize with lookahead, enqueue.
///
/// Deliberately small, because most of what a reading needs already exists.
/// `SpeechPlaybackEngine` owns a FIFO utterance queue that drains on finish, ducks the music
/// through `ControllerSpeechDucker` (restoring the exact prior level rather than pausing), and
/// drives the speaking HUD. This type feeds that queue; it does not build one.
///
/// **Why chunked rather than one call.** A 3000-word article is roughly 30 seconds of synthesis
/// before the first sound, cannot be stopped cleanly part-way, and — because Kokoro returns a WAV
/// with no word timings — could never highlight anything finer than "the whole document". Chunking
/// at sentences fixes all three: first audio lands in about a second, stopping is immediate, and
/// one sentence per utterance is the read-along granularity the server path can actually support.
///
/// `@Observable` so the "Save Reading" affordances can appear the moment there is something to
/// save and vanish when there isn't, rather than being permanently enabled and explaining itself
/// in an alert after the fact.
@Observable
@MainActor
final class ReadAloudCoordinator {

    private let music: MusicModel
    @ObservationIgnored
    private var task: Task<Void, Never>?

    /// Injectable so tests can exercise the pipeline without a TTS host on the LAN. Production
    /// wiring is `SpeechService.synthesize`, unchanged.
    @ObservationIgnored
    var synthesize: (String, SpeechConfig.Voice) async throws -> Data = { text, voice in
        try await SpeechService.synthesize(text: text, voice: voice)
    }

    /// How many rendered chunks may wait behind the one playing. Two is enough to cover the gap
    /// between utterances without rendering (and writing to disk) a whole article that the user
    /// may stop after one sentence.
    private let lookahead = 2

    /// True while a reading is being prepared or spoken. Distinct from `music.speech.isSpeaking`,
    /// which is also true for an agent's spoken summary.
    private(set) var isReading = false

    /// What the reading is, whole, for the HUD. Kept in memory only — readings are never
    /// persisted, by decision, so this dies with the reading.
    private(set) var fullText: String?

    /// Everything an export needs to render the last reading again.
    ///
    /// The chunks here are the *prepared* ones — normalized and through the redactor — so an
    /// export cannot reintroduce something the speaker was protected from. In memory only, and
    /// replaced wholesale when the next reading starts: this is not a store, and nothing here
    /// outlives the process.
    struct Exportable: Equatable {
        let chunks: [String]
        let voice: SpeechConfig.Voice
        let sourceName: String?
        let startedAt: Date
    }

    /// Unfinished readings, for "pick up where I left off".
    ///
    /// Injectable, and that is not decoration: the default store writes to Application Support,
    /// so a test constructing a coordinator without this would quietly read and write the user's
    /// real saved readings.
    let unfinished: UnfinishedReadings

    /// Identity of the reading in progress, so its saved position can be updated or removed
    /// without a second reading clobbering it.
    @ObservationIgnored private var currentReadingID: UUID?
    /// Where each chunk lands in the HUD document, so the engine's `spokenRange` can be mapped
    /// back to a chunk index when the reading stops. Cheaper and more honest than tracking
    /// "enqueued" — the coordinator runs two chunks ahead of what is actually being spoken, and
    /// resuming from the enqueued position would silently skip whatever was still in the queue.
    @ObservationIgnored private var currentRanges: [NSRange] = []
    /// Chunks handed to the engine so far in this reading. When synthesis falls behind playback
    /// the engine's queue drains and it ends its session, dropping `reading`; every chunk handed
    /// over has then been spoken, so this is where the reading got to.
    @ObservationIgnored private var enqueuedChunks = 0

    /// The last reading that was started, exportable until another one replaces it.
    ///
    /// Deliberately **not** cleared by `stop()`. Stopping a reading part-way is a normal thing to
    /// do — you have heard enough — and it should not also throw away the ability to keep the
    /// article you were listening to.
    private(set) var exportable: Exportable?

    /// The live coordinator, for the menu item and the HUD button that offer to save a reading.
    ///
    /// A lookup, not a second owner: `BatonApp` holds the instance for the app's lifetime and this
    /// is weak, matching how `ScreenTextReader.shared` and `ReadAloudHotKey.shared` are reached
    /// from the same feature.
    @ObservationIgnored
    private(set) static weak var current: ReadAloudCoordinator?

    init(music: MusicModel, unfinished: UnfinishedReadings = UnfinishedReadings()) {
        self.music = music
        self.unfinished = unfinished
        Self.current = self
        // Load at launch so the Resume menu is populated the first time it is opened, and so an
        // expired entry is pruned on start rather than lingering until something else writes.
        unfinished.loadIfNeeded()
    }

    // MARK: - Reading

    /// Speak a capture, or queue it behind one already being read.
    ///
    /// The comment here said "replaces any reading already in progress" for a while after the
    /// code stopped doing that. See `pending` for why it queues now, and note the
    /// same drift is what hid a scrobbling bug in `ScrobbleService`: a doc comment describing
    /// the intent while the code below it did something else.
    func read(_ capture: ScreenTextReader.Capture) {
        pending.append(capture)
        music.speech.pendingReadings = pending.count
        if !isReading { startNextReading() }
    }

    /// Readings waiting behind the one being spoken, oldest first.
    ///
    /// **This used to replace rather than queue**, and that was right while a person selecting
    /// text was the only caller: you highlight a new paragraph because you want *that* one now.
    /// The `read_aloud` MCP tool added a caller meaning the opposite — an agent handing
    /// over three articles means "read me these three" — and got no signal that the first two had
    /// been cancelled mid-sentence. It also sat beside a summary queue that holds everything,
    /// which made the inconsistency plain: several summaries were all read, several articles were
    /// not.
    ///
    /// "I want this one *now*" is still available, and is what stopping is for: `stop()` clears
    /// the queue as well as the reading, so × on the window means all of it.
    @ObservationIgnored private var pending: [ScreenTextReader.Capture] = []

    /// Start the next queued reading, if any and if nothing is being read.
    private func startNextReading() {
        guard !isReading, !pending.isEmpty else { return }
        let capture = pending.removeFirst()
        music.speech.pendingReadings = pending.count
        if capture.gist {
            readGist(capture)
        } else {
            speak(prepared: capture.text, profile: capture.profile, sourceName: capture.sourceName)
        }
    }

    /// Summarize first, then speak the summary.
    ///
    /// The text is redacted and normalized *before* it reaches the model, not just before it
    /// reaches the speaker. Summarizing sends the text somewhere — even a LAN host is somewhere —
    /// and a token in a terminal buffer should not make that trip either.
    private func readGist(_ capture: ScreenTextReader.Capture) {
        let cleaned = SpeakableText.prepare(capture.text, profile: capture.profile).joined(separator: " ")
        guard !cleaned.isEmpty else { return }

        isReading = true
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let summary = try await TranscriptSummarizer.summarize(
                    text: cleaned,
                    config: RemoteControlSettings().naturalLanguage
                )
                guard !Task.isCancelled else { return }
                self.speak(prepared: summary, profile: .generic, sourceName: capture.sourceName)
            } catch {
                self.isReading = false
                let message = (error as? TranscriptSummarizer.SummaryError)?.message ?? error.localizedDescription
                readAloudLog.notice("gist unavailable: \(message)")
                Self.explain(message)
            }
        }
    }

    /// The unavailable state, said plainly. Following the precedent the conversation eval set:
    /// a model that is not configured is *not measurable*, not broken — but the person who just
    /// chose "Summarize with Baton" and heard nothing needs to be told which.
    private static func explain(_ message: String) {
        report(title: "Baton can't summarize that yet", message: message)
    }

    /// One alert for every "this didn't happen, and here is why" in read aloud, so a failed
    /// summary and a failed export are told the same way.
    private static func report(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func speak(prepared raw: String, profile: SpeakableText.SourceProfile, sourceName: String?) {
        let chunks = SpeakableText.prepare(raw, profile: profile)
        guard !chunks.isEmpty else {
            readAloudLog.notice("nothing speakable in the selection after normalization")
            return
        }
        let (document, ranges) = Self.layout(chunks)
        fullText = document
        isReading = true

        // Hand the HUD the whole reading up front, highlighting the first sentence. The engine
        // advances the range as each utterance starts.
        music.speech.reading = .init(text: document, spokenRange: ranges[0])

        let voice = resolvedVoice(for: profile, text: document)
        let startedAt = Date()
        // Recorded before a single chunk is synthesized, so a reading stopped after one sentence
        // is still exportable in full — the export re-renders from the text, not from the audio.
        exportable = Exportable(chunks: chunks, voice: voice, sourceName: sourceName, startedAt: startedAt)
        let id = resumingID ?? UUID()
        resumingID = nil
        currentReadingID = id
        currentRanges = ranges
        enqueuedChunks = 0
        music.speech.firstUnheardReadingRange = nil
        task = Task { [weak self] in
            let completed = await self?.speak(chunks, ranges: ranges, voice: voice) ?? false
            guard let self else { return }
            // Every chunk is handed over, but up to `lookahead` of them are still to be heard.
            // The next reading waits for them: starting it here put its document on the HUD
            // over this one's last sentences, and a Stop then saved its place from this
            // reading's highlight.
            if completed { await self.waitForTheTail() }
            self.isReading = false
            // Cancelled means `stop()` ran, and it has already saved the position.
            guard !Task.isCancelled else { return }
            if completed, let unheard = self.firstUnheardChunk() {
                // Every chunk was handed over, but from this one on nothing could play (no
                // usable output device): not read. The place is kept where the silence began,
                // and if nothing at all was heard, any place saved before is left as it was
                // (the store reads index 0 as "nothing to resume" and would drop it).
                if unheard > 0 { self.recordPosition(id: id, at: unheard) }
            } else if completed {
                // Ran to the end: nothing to come back to, so drop any saved position rather
                // than leaving a finished article in the Resume menu.
                self.unfinished.remove(id: id)
                self.startNextReading()
            } else {
                // Ended early — the TTS host failed with the fallback switched off. Keep the
                // place. Removing here was the first version of this code and it was wrong in a
                // way that only bites when something else has already gone wrong: you lose the
                // article *because* synthesis broke.
                self.recordPosition(id: id)
            }
        }
    }

    /// Until the engine has spoken everything this reading handed it, or the reading is stopped.
    private func waitForTheTail() async {
        while !Task.isCancelled, music.speech.isSpeaking || music.speech.queuedCount > 0 {
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    /// Set while a resumed reading is being started, so it keeps the identity of the entry it
    /// came from instead of forking a second one every time you resume the same article.
    @ObservationIgnored private var resumingID: UUID?

    // MARK: - Resuming

    /// Start an unfinished reading again from where it stopped.
    ///
    /// The stored chunks are re-spoken from `resumeIndex`, not re-prepared: they are already
    /// normalized and already through the redactor, and re-running preparation on them could
    /// only change what you hear relative to what you heard before the interruption.
    /// Resuming replaces rather than queues: choosing an article from the Resume menu is an
    /// explicit "this one, now", the same as it always was.
    func resume(_ entry: UnfinishedReadings.Entry) {
        stop()
        guard let remaining = Self.remainingText(of: entry) else {
            unfinished.remove(id: entry.id)
            return
        }
        resumingID = entry.id
        // `prepare` is idempotent on already-prepared text, and going back through it keeps this
        // path identical to every other reading rather than a second way in.
        speak(prepared: remaining, profile: .generic, sourceName: entry.sourceName)
    }

    /// What a resume should actually say: everything from `resumeIndex` on, and nothing before it.
    ///
    /// Split out so it can be asserted without driving synthesis. **A resume that silently
    /// restarts from the top looks like success from the outside** — audio plays, the HUD fills,
    /// the entry disappears from the menu — and would pass any test that only checks that
    /// something was spoken. This is the one property of an internal task worth pinning, and it is
    /// exactly the one a human validating by ear could also miss on a long article.
    ///
    /// Nil when nothing is left, which is the caller's cue to forget the entry rather than
    /// start a reading with no words in it.
    static func remainingText(of entry: UnfinishedReadings.Entry) -> String? {
        let remaining = entry.chunks.dropFirst(max(0, entry.resumeIndex))
        guard !remaining.isEmpty else { return nil }
        return remaining.joined(separator: " ")
    }

    /// How far the *engine* has actually got, as a chunk index. Derived from the range it is
    /// speaking rather than from what has been enqueued, because those differ by the lookahead.
    private func spokenChunkIndex() -> Int {
        guard let spoken = music.speech.reading?.spokenRange else { return enqueuedChunks }
        guard let index = currentRanges.firstIndex(where: { $0.location == spoken.location }) else { return 0 }
        return index
    }

    /// Join the chunks into the document the HUD renders, and record where each one lands in it.
    ///
    /// Kept as one function so the text and the offsets cannot drift: computing the ranges
    /// separately from the join is exactly how a highlight ends up one separator out per
    /// sentence, which is invisible at chunk one and badly wrong by chunk forty.
    ///
    /// The offset is kept as a running UTF-16 count. Measuring the growing document on every
    /// chunk re-counted all of it each time, which is quadratic over a book and slow for any text
    /// that is not ASCII, where a Swift string's UTF-16 length is not stored (F6).
    static func layout(_ chunks: [String]) -> (document: String, ranges: [NSRange]) {
        var document = ""
        var ranges: [NSRange] = []
        ranges.reserveCapacity(chunks.count)
        var location = 0
        for (index, chunk) in chunks.enumerated() {
            if index > 0 { document += " "; location += 1 }
            let length = chunk.utf16.count
            ranges.append(NSRange(location: location, length: length))
            document += chunk
            location += length
        }
        return (document, ranges)
    }

    /// Stop a reading: cancel synthesis still in flight *and* stop playback.
    ///
    /// Both halves are required. Cancelling only the task leaves the already-queued chunks
    /// playing; stopping only the engine leaves this loop happily rendering more chunks into a
    /// queue the user has just emptied.
    func stop() {
        // Save before anything is cleared: `music.speech.reading` is the only record of where the
        // engine got to, and the lines below deliberately drop it.
        if isReading, let id = currentReadingID { recordPosition(id: id) }
        currentReadingID = nil
        currentRanges = []
        // Stopping means stopping, including what has not started. Leaving the queue would make
        // × on the window dismiss one article and start the next, which is the shape of the bug
        // that made closing the window feel broken in the first place.
        pending.removeAll()
        music.speech.pendingReadings = 0
        task?.cancel()
        task = nil
        if isReading { music.speech.stop() }
        // Explicit rather than relying on `endSession`: stopping before anything began speaking
        // never reaches that path, and a stale reading left on the engine would keep the HUD
        // showing a document nobody is reading.
        music.speech.reading = nil
        isReading = false
        fullText = nil
    }

    // MARK: - The pipeline

    /// Consecutive synthesis failures before a reading gives up on the host for good.
    ///
    /// Not one. A single failure used to latch the built-in voice for the rest of the reading,
    /// and the most common cause of a single failure turned out to be entirely recoverable: the
    /// TTS host closes idle keep-alive connections, so the first request after a gap — and a
    /// reading is mostly gaps, since it renders only `lookahead` ahead of playback — dies on a
    /// dead socket while the host is perfectly healthy. The audible result was a long article
    /// that changed voice part-way through and stayed changed.
    ///
    /// Two rather than more, because the other half of the original reasoning still holds: a
    /// genuinely unreachable host must not make every sentence wait out a connection timeout.
    /// Two failures in a row is enough to tell "the box is gone" from "that socket was stale",
    /// and `SpeechService` already retries once inside each attempt.
    private static let failuresBeforeFallback = 2

    /// What a reading does after a chunk fails to synthesize.
    enum AfterFailure: Equatable {
        case stop, systemVoiceForThisChunk, systemVoiceForTheRest
    }

    /// No server set up is not a failure to count: `SpeechService` sent nothing, and the system
    /// voice reads the whole thing whatever the fallback switch says, because there is no server
    /// to fall back from (O3). A real failure keeps its handling: stop with the
    /// fallback off, else the built-in voice for this chunk, and for the rest once the host has
    /// failed `failuresBeforeFallback` times running.
    static func afterFailure(_ error: Error, fallbackEnabled: Bool, consecutiveFailures: Int) -> AfterFailure {
        if (error as? SpeechService.SynthError)?.isNotSetUp == true { return .systemVoiceForTheRest }
        guard fallbackEnabled else { return .stop }
        return consecutiveFailures >= failuresBeforeFallback ? .systemVoiceForTheRest : .systemVoiceForThisChunk
    }

    /// Returns whether the whole reading was spoken. False means it ended early, which today
    /// means the TTS host failed with the fallback off.
    @discardableResult
    private func speak(_ chunks: [String], ranges: [NSRange], voice: SpeechConfig.Voice) async -> Bool {
        // Counted, not latched on the first failure. Reset by any success, so one bad chunk in
        // the middle of a long reading costs that sentence rather than every sentence after it.
        var consecutiveFailures = 0
        var hostIsDown = false

        for (index, chunk) in chunks.enumerated() {
            if Task.isCancelled { return false }
            let range = ranges[index]

            // Stay `lookahead` ahead of playback rather than rendering everything up front.
            while music.speech.queuedCount >= lookahead {
                if Task.isCancelled { return false }
                try? await Task.sleep(for: .milliseconds(120))
            }
            if Task.isCancelled { return false }

            if hostIsDown {
                enqueue(.native(chunk), chunk, range)
                continue
            }
            do {
                let audio = try await synthesize(chunk, voice)
                if Task.isCancelled { return false }
                let url = try BatonMCPSpeakTools.writeTemp(audio)
                consecutiveFailures = 0
                enqueue(.file(url), chunk, range)
            } catch {
                // Stopped while this chunk rendered: it belongs to a reading nobody wants now.
                if Task.isCancelled { return false }
                consecutiveFailures += 1
                // The error, not a guess at it. This line used to say "TTS host unreachable"
                // and discard `error` — asserting a cause it had not established, while the
                // host was answering in 15 ms. The reason lives in the thrown `SynthError`.
                let reason = (error as? SpeechService.SynthError)?.message ?? error.localizedDescription
                switch Self.afterFailure(error, fallbackEnabled: SpeechConfig.fallbackEnabled,
                                         consecutiveFailures: consecutiveFailures) {
                case .stop:
                    readAloudLog.error("synthesis failed and fallback is off. Stopping the reading: \(reason, privacy: .public)")
                    return false
                case .systemVoiceForTheRest:
                    hostIsDown = true
                    readAloudLog.notice("the rest of this reading is in the built-in voice: \(reason, privacy: .public)")
                case .systemVoiceForThisChunk:
                    readAloudLog.notice("one chunk failed, still trying the host: \(reason, privacy: .public)")
                }
                enqueue(.native(chunk), chunk, range)
            }
        }
        return true
    }

    /// Hand one chunk to the engine, giving the HUD its document back first if the engine ended
    /// its session while this chunk was still rendering. Not during a live interpretation: the
    /// engine refuses every utterance then, so nothing here would be shown or heard.
    private func enqueue(_ utterance: SpeechPlaybackEngine.Utterance, _ chunk: String, _ range: NSRange) {
        guard !music.speech.interpretationActive else { return }
        if music.speech.reading == nil, let fullText {
            music.speech.reading = .init(text: fullText, spokenRange: range)
        }
        music.speech.play(utterance, text: chunk, documentRange: range)
        enqueuedChunks += 1
    }

    /// Save where this reading got to, so it can be resumed.
    private func recordPosition(id: UUID, at index: Int? = nil) {
        guard let reading = exportable else { return }
        unfinished.record(id: id, chunks: reading.chunks, resumeIndex: index ?? spokenChunkIndex(),
                          sourceName: reading.sourceName, startedAt: reading.startedAt)
    }

    /// The chunk where this reading's first unplayable clip was, if one was.
    private func firstUnheardChunk() -> Int? {
        guard let unheard = music.speech.firstUnheardReadingRange else { return nil }
        return currentRanges.firstIndex { $0.location == unheard.location }
    }

    // MARK: - Saving a reading

    /// Whether there is a reading to save. Drives the menu item and the HUD button.
    var canExport: Bool { exportable != nil }

    @ObservationIgnored
    private var exportTask: Task<Void, Never>?

    /// Ask where to keep the last reading, then render it there as one M4A.
    ///
    /// **A save panel rather than a folder, deliberately.** Readings are not persisted
    /// (`specs/read-aloud.md`, decision 1), and a fixed export folder would be indistinguishable
    /// from the persistence this feature promised not to do. Choosing a destination each time is
    /// what makes an export a per-item exception the person performs rather than a store the app
    /// keeps — and it is why nothing about this changes for anyone who never uses it.
    func saveLastReading() { saveLastReading(toClippings: false) }

    /// Keep the last reading in Baton, where it plays like anything else.
    ///
    /// Same synthesis as the file export — the difference is only where the audio lands. Kept in
    /// Application Support rather than a folder the person picked, because this copy is Baton's
    /// to manage: it appears in Clippings, plays through the ordinary player, and is deleted from
    /// there rather than from the Finder.
    func keepLastReadingAsClipping() { saveLastReading(toClippings: true) }

    private func saveLastReading(toClippings: Bool) {
        guard let reading = exportable else {
            Self.report(title: "Nothing to save yet", message: "Read something aloud first, then save it.")
            return
        }

        if toClippings {
            keepAsClipping(reading)
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.nameFieldStringValue = ReadAloudExport.suggestedName(
            sourceName: reading.sourceName, startedAt: reading.startedAt
        )
        panel.title = "Save Reading"
        panel.message = "Baton reads it again to make the file, so this takes a moment."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        // A second save replaces the first rather than racing it into the same synthesizer.
        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { self.exportTask = nil }
            self.music.music.postToast("Saving the reading…", symbol: "waveform", seconds: 4)
            do {
                try await ReadAloudExport.write(
                    chunks: reading.chunks,
                    voice: reading.voice,
                    to: destination,
                    synthesize: self.synthesize
                ) { fraction in
                    guard fraction < 1 else { return }
                    self.music.music.postToast(
                        "Saving the reading… \(Int(fraction * 100))%", symbol: "waveform", seconds: 4
                    )
                }
                self.music.music.postToast("Reading saved to \(destination.lastPathComponent)", seconds: 3)
                await self.offerToSendToTheGateway(destination)
            } catch is CancellationError {
                readAloudLog.notice("export cancelled")
            } catch {
                Self.report(
                    title: "Baton couldn't save that reading",
                    message: error.localizedDescription
                )
            }
        }
    }

    /// Render the reading and hand it to the clipping store.
    ///
    /// Written to a temp file first and then *moved* in, so the store never sees a half-rendered
    /// file: `ClippingStore.adopt` renames, which is atomic within a filesystem. A failure leaves
    /// the temp file, which the launch sweep clears, rather than an entry pointing at nothing.
    private func keepAsClipping(_ reading: Exportable) {
        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            defer { self.exportTask = nil }
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("baton-clip-\(UUID().uuidString).m4a")
            self.music.music.postToast("Keeping the reading…", symbol: "waveform", seconds: 4)
            do {
                let inVoice = try await ReadAloudExport.write(
                    chunks: reading.chunks, voice: reading.voice, to: staged,
                    synthesize: self.synthesize
                ) { fraction in
                    guard fraction < 1 else { return }
                    self.music.music.postToast(
                        "Keeping the reading… \(Int(fraction * 100))%", symbol: "waveform", seconds: 4
                    )
                }
                let title = ReadAloudExport.suggestedName(
                    sourceName: reading.sourceName, startedAt: reading.startedAt
                ).replacingOccurrences(of: ".m4a", with: "")
                // The text travels with it. That is what makes a clipping findable by what is
                // said in it rather than only by the name it was given.
                let item = try self.music.clippings.adopt(
                    staged, title: title, sourceName: reading.sourceName,
                    durationSeconds: nil, text: reading.chunks.joined(separator: " "),
                    sha256: nil,
                    // Its voice, for Change Voice…; none when the built-in voice
                    // stood in for part of it.
                    voice: inVoice ? "\(reading.voice.engine.rawValue):\(reading.voice.voice)" : nil,
                    now: Date()
                )
                self.music.music.postToast("Kept in Clippings", symbol: "waveform.circle", seconds: 3)

                // Offer it to the gateway so the phone can collect it.
                //
                // This was missing, and the omission was backwards: exporting to a folder — the
                // action that hands the file to *you* and forgets it — uploaded, while keeping it
                // in Baton did not. Keeping is the one that means "I want this", and so the one
                // whose result you would expect on your other devices.
                //
                // After adopting rather than before, and from the adopted URL rather than the
                // staging path: the file has moved by then, and uploading the copy that no longer
                // exists would fail silently on a path nobody watches.
                // The title and source the Mac itself shows, so the phone's list reads the same.
                // `title` is `suggestedName` minus its extension, so putting it back yields the
                // exact name the export panel would have offered.
                await self.offerToSendToTheGateway(
                    item.url, quietly: true,
                    name: "\(title).\(item.url.pathExtension.isEmpty ? "m4a" : item.url.pathExtension)",
                    origin: reading.sourceName
                )
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: staged)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                Self.report(title: "Baton couldn't keep that reading",
                            message: error.localizedDescription)
            }
        }
    }

    /// Park the exported file on the home gateway, so the phone can collect it.
    ///
    /// Silent when no gateway is configured, which is the common case: someone who exports a
    /// reading to keep it on this Mac should not be told about a feature they have not set up.
    /// Failures are a toast rather than an alert for the same reason — the file they asked for is
    /// already saved, and this is a bonus on top of it.
    /// - Parameter quietly: suppress the success toast. A clipping has already said "Kept in
    ///   Clippings", and a second banner announcing it also went to the gateway is noise about
    ///   plumbing. Failures are still surfaced, because "it is on this Mac but did not reach your
    ///   other devices" is a different state from "it is saved", and silence would imply the
    ///   stronger one.
    /// - Parameters:
    ///   - name: what the other device should call it. Defaults to the file's own name, which is
    ///     right for an export (the save panel's name is meaningful) and **wrong for a clipping**,
    ///     whose file on disk is named by a UUID. The phone derives its title from this, so
    ///     passing the path's last component put `275a11c0-07ca-4e37…` on screen where the Mac
    ///     showed "Ghostty 2026-08-29 15.17".
    ///   - origin: where it came from. Defaults to this machine's name. For a clipping the
    ///     meaningful answer is the *application* the reading was taken from, which is what the
    ///     Mac shows as the subtitle; the machine is implicit when every device is yours.
    private func offerToSendToTheGateway(_ fileURL: URL, quietly: Bool = false,
                                         name: String? = nil, origin: String? = nil) async {
        guard let gateway = BearerGateway.configured() else { return }

        let files = GatewayFiles(gatewayURL: gateway.url, token: gateway.token)
        do {
            let sent = try await files.upload(
                fileURL,
                name: name ?? fileURL.lastPathComponent,
                contentType: "audio/mp4",
                origin: origin ?? Host.current().localizedName ?? "Mac"
            )
            readAloudLog.notice("reading uploaded to the gateway (\(sent.size) bytes)")
            // The digest is what the *other* device deduplicates on, so it is recorded only once
            // the file has actually landed. A clipping that never uploaded has no digest, which
            // is the honest state rather than a claim that it is elsewhere.
            if let digest = sent.sha256, let match = music.clippings.items.first(where: { $0.url == fileURL }) {
                music.clippings.setSHA256(id: match.id, to: digest)
            }
            if !quietly {
                music.music.postToast("Sent to your other devices", symbol: "iphone", seconds: 3)
            }
        } catch {
            // Named, not swallowed: "it did not reach the gateway" and "the gateway refused it"
            // are different problems, and the log line is where the difference survives.
            readAloudLog.error("could not send the reading to the gateway: \(error.localizedDescription, privacy: .public)")
            music.music.postToast("Saved, but not sent to your other devices", symbol: "exclamationmark.triangle", seconds: 4)
        }
    }

    /// Which voice reads this source.
    ///
    /// Per-source voices are off by default (decision 3), so unless the user turned them on
    /// every reading uses the configured default. When they are on, `browser` and `terminal`
    /// resolve through the same user-editable `SpeechConfig` category map as `ops` and `deploy`
    /// — one mechanism, not a second lookup table.
    private func resolvedVoice(for profile: SpeakableText.SourceProfile, text: String) -> SpeechConfig.Voice {
        // Language wins over source. Reading Spanish in an English voice is a worse outcome
        // than losing the "this came from a browser" cue, and it is the one a listener notices
        // immediately.
        if let language = Self.languageCategory(for: text) {
            return SpeechConfig.resolve(category: language, explicitVoice: nil, engineOverride: nil)
        }
        let category = ReadAloudSettings.perSourceVoices
            ? ScreenTextReader.voiceCategory(for: profile)
            : nil
        return SpeechConfig.resolve(category: category, explicitVoice: nil, engineOverride: nil)
    }

    /// The voice category for the reading's language, or `nil` to leave the choice alone.
    ///
    /// Three deliberate restraints, each of which is the difference between helpful and
    /// irritating:
    ///
    /// 1. **Detected once, over the whole reading** — never per chunk. A Spanish quotation
    ///    inside an English article must not flip the voice for one paragraph and back.
    /// 2. **A confidence floor**, because `NLLanguageRecognizer` will happily name a language
    ///    for three words of a log line.
    /// 3. **Only when a voice is actually mapped** for that language. An unmapped language
    ///    reads in the configured voice rather than refusing or picking something odd —
    ///    `SpeechConfig.resolve` would silently fall back to `default` anyway, but then a
    ///    *source* voice would have been discarded for nothing.
    ///
    /// On-device, no network, no permission.
    static func languageCategory(for text: String, minimumConfidence: Double = 0.85) -> String? {
        // Too short to judge. Language recognition on a fragment is guesswork, and guessing
        // wrong here is audible.
        guard text.count >= 40 else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage else { return nil }
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        guard (hypotheses[language] ?? 0) >= minimumConfidence else { return nil }

        // English is the assumed default everywhere in this app; naming it as a category would
        // override a perfectly good source voice for no gain.
        let code = language.rawValue
        guard code != "en" else { return nil }
        return SpeechConfig.voiceMap()[code] != nil ? code : nil
    }
}

// MARK: - Note on history

/// Readings write nothing to `SpeechHistory`, and that is **structural rather than a flag**:
/// the only `speechHistory.record(...)` call in the app is in `BatonMCPSpeakTools.run`, which
/// serves the `speak_summary` tool. A reading talks to `SpeechPlaybackEngine` directly and so
/// cannot reach it. `ReadAloudHistoryTests` asserts this, because "no code path happens to call
/// it" is exactly the kind of property that a later refactor breaks silently — and the cost
/// would be a 50-entry store evicting a user's spoken summaries on one long article.
let readAloudLog = Logger(subsystem: "io.tonebox.baton", category: "read-aloud")
