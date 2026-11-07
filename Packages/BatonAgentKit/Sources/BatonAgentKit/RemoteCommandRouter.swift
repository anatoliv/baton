// Reads the player's live state through `RemotePlayerContext` (BatonSubsonicModels) rather than
// through `StreamingPlaybackController` itself. It only ever needed three read-only properties,
// and naming the concrete type pulled the whole audio engine into every consumer of this package
// — which is what kept the gateway from building on Linux. See the protocol for the full story.
// The gateway builds the same package on Linux for the agent loop alone.
#if canImport(AVFoundation)
import Foundation
import BatonSubsonicKit
import BatonSubsonicModels

// MARK: - Router

/// The shared brain behind both bridges: authorize, parse, dispatch, format.
/// Platform adapters own transport only, so Telegram and Discord can never drift
/// apart in what they accept or what they permit.
@MainActor
public final class RemoteCommandRouter {
    /// The feedback log, when the host keeps one. Every answer given over a chat bridge is
    /// recorded here for the same reason the phone's are: a log that covers one surface and
    /// silently skips the others is worse than none, because it looks complete.
    public var feedbackLog: FriendFeedbackLog?
    /// What this person has said the friend got wrong, fed back into its prompt.
    public var learning: FriendLearningStore?

    private let player: any RemotePlayerContext
    private let tools: RemoteToolSurface
    private let settings: RemoteControlSettings
    /// Short per-chat memory, so "select one of them" has something to select
    /// from. In memory only, and never sent for typed commands — only the
    /// natural-language path needs the context.
    let conversation: RemoteConversationLog
    /// Questions waiting on an answer, and their auto-pick timers.
    let pending = RemotePendingChoices()
    /// What the owner listens to, read from the server and refreshed daily.
    let taste = RemoteTasteDigest()
    /// The few things the server can't answer, and what was recently played.
    let memory = RemoteMemoryStore()
    /// How long silence is allowed to last before the recommended option runs.
    /// Injectable so tests don't wait out the real one.
    var autoPickDelay: TimeInterval = RemotePendingChoices.autoPickAfter

    /// How an unprompted message reaches the chat — set by `RemoteControlService`,
    /// which owns the bridges. Needed because an auto-picked choice speaks long
    /// after the request that caused it has been answered.
    var deliver: (@MainActor (RemoteReply, RemotePlatform, String) async -> Void)?

    /// Injectable so tests can exercise routing without a network call.
    /// `@MainActor` for the reason spelled out on `resolveAgent` below — this
    /// one's default happens to touch nothing isolated, which is exactly how it
    /// stays safe by accident until someone edits it.
    var resolveNaturalLanguage: @MainActor (
        String, RemoteControlSettings.NaturalLanguageConfig, RemoteToolSchemas,
        [RemoteConversationLog.Turn], String?
    ) async throws -> RemoteNaturalLanguage.Resolution = {
        try await RemoteNaturalLanguage.resolve(
            $0, config: $1, tools: $2, history: $3, playerContext: $4)
    }

    /// The agent loop, injectable for the same reason: tests need the routing
    /// and the auto-pick without a model or a music server.
    ///
    /// `@MainActor` on the *type* is load-bearing, not decoration. Without it
    /// the stored closure is non-isolated, so invoking it hops off the main
    /// actor — and everything it reaches (the injected tool surface)
    /// is main-actor-isolated. That shipped in 0.13.0 and killed the app on the
    /// first agent-mode message: `swift_task_checkIsolated` → SIGTRAP, inside
    /// `definitions()`, before a single byte went to the model. The compiler
    /// infers the isolation of the closure *literal* from its context here and
    /// then loses it at the call site, so nothing warns.
    lazy var resolveAgent: @MainActor (
        String, [RemoteConversationLog.Turn], String?, String
    ) async throws -> RemoteAgent.Outcome = { [weak self] message, history, context, chatKey in
        guard let self else { throw RemoteNaturalLanguage.Failure.notConfigured }
        return try await RemoteAgent.run(
            message: message,
            history: history,
            playerContext: context,
            config: self.settings.naturalLanguage,
            tools: RemoteAgent.toolSchemas(definitions: self.tools.definitions()),
            runTool: { [weak self] call in
                guard let self else { return ("Baton went away.", true) }
                if call.name == "remember" {
                    return self.remember(call, ownerSaid: [message] + history.filter { $0.role == "user" }.map(\.text))
                }
                let (text, isError) = await self.tools.run(
                    name: call.name,
                    arguments: call.jsonArguments,
                    sessionID: nil
                )
                guard !isError else { return (text, true) }
                // Strip the telemetry, fit the budget, then attach the facts
                // Baton holds and the model can't see. See RemoteAgentResults.
                let shaped = RemoteAgentResults.shape(text)
                return (RemoteAgentResults.annotate(
                    shaped, tool: call.name, memory: self.memory,
                    recentPicks: self.memory.recentPicks(key: chatKey)), false)
            },
            learned: self.learning?.promptBlock
        )
    }

    init(
        player: any RemotePlayerContext,
        tools: RemoteToolSurface,
        settings: RemoteControlSettings,
        conversation: RemoteConversationLog = RemoteConversationLog()
    ) {
        self.player = player
        self.tools = tools
        self.settings = settings
        self.conversation = conversation
    }

    // MARK: Entry point

    func handle(_ inbound: RemoteInbound) async -> RemoteReply? {
        let reply = await route(inbound)
        // Remember the exchange whatever produced it: a follow-up to a *typed*
        // command ("play dido" → "actually, the live one") needs the same
        // context as a follow-up to a spoken one.
        if let reply {
            conversation.record(
                key: RemoteConversationLog.key(for: inbound),
                user: inbound.text,
                assistant: reply.text
            )
        }
        return reply
    }

    private func route(_ inbound: RemoteInbound) async -> RemoteReply? {
        // Rating the last answer, before anything else looks at the text.
        //
        // Deliberately ahead of the parser: a lone "👎" is not a command and is not a
        // question, and letting it fall through to the model would have it earnestly
        // interpret a complaint about itself as a request for music.
        if isAuthorized(inbound), let reply = rateLastExchange(inbound) { return reply }

        let action = RemoteCommandParser.parse(inbound.text)
        if case .ignore = action { return nil }

        // Any message from an authorized sender retires the pending question —
        // an answer resolves it, and anything else means they've moved on and
        // must not have music start under them a minute later.
        //
        // Authorization is checked *first*, unlike everything below: in a group
        // chat a stranger can send messages Baton ignores, and silently
        // cancelling someone else's pending question is still an effect.
        if isAuthorized(inbound), let asked = pending.clear(key: RemoteConversationLog.key(for: inbound)),
           let choice = RemotePendingChoices.resolve(inbound.text, in: asked) {
            return await runChosen(choice, for: inbound)
        }

        // Authorization first — an unknown sender may do exactly one thing.
        guard isAuthorized(inbound) else {
            if case let .link(code) = action {
                guard settings.matchesLinkCode(code) else {
                    remoteLog.error("Rejected a bad link code from \(inbound.platform.rawValue, privacy: .public)")
                    if settings.isLinkingLocked {
                        return .plain("Too many wrong link codes. Press New code in Baton → Settings → Remote, then send that one.")
                    }
                    return .plain("That link code isn't right. Baton → Settings → Remote shows the current one.")
                }
                settings.authorize(sender: inbound.senderID, on: inbound.platform)
                return .player("Linked. You can control Baton from here now: send `help` for the commands.")
            }
            remoteLog.notice("Ignoring message from unauthorized \(inbound.platform.rawValue, privacy: .public) sender")
            return .plain(
                "This chat isn't authorized to control Baton. Open Baton → Settings → Remote "
                    + "and send me `/link` followed by the code shown there."
            )
        }

        switch action {
        case .ignore:
            return nil

        case .help:
            return .plain(Self.helpText)

        case .forget:
            conversation.forget(key: RemoteConversationLog.key(for: inbound))
            return .plain("Forgotten. The next message starts fresh.")

        case let .malformed(_, text, hint):
            // The verb matched and its argument didn't, which almost always
            // means the sentence was doing more than the verb's grammar allows
            // — "rate 4 this track and list similar by the same artist" is two
            // requests, and the parser can only see the first three characters
            // of the first one. Hand the whole thing to the model when there is
            // one; otherwise say what the verb wanted, not the entire manual.
            guard settings.naturalLanguage.isConfigured else { return .plain(hint) }
            switch await askTheModel(text, inbound) {
            case let .success(reply): return reply
            case .failure: return .plain(hint)
            }

        case .memories:
            return .plain(memory.listing())

        case let .forgetMemory(id):
            guard let id else {
                memory.forgetEverything()
                return .plain("Cleared. I'm not keeping anything about you now.")
            }
            guard let removed = memory.forget(id: id) else {
                return .plain("No memory numbered \(id). `memories` shows what I keep.")
            }
            return .plain("Forgotten: \(removed.text)")

        case .link:
            return .plain("This chat is already linked.")

        case let .tool(call):
            let reply = await run(call)
            // A command matched, but its literal reading found nothing. When the
            // words could have meant something else — "play the second one" is a
            // reference, not a song title — the model has the conversation and
            // can say which. Only for tools that resolve a free-text query, and
            // only once: the retry's own result stands.
            if reply.isFailure,
               Self.queryTools.contains(call.name),
               settings.naturalLanguage.isConfigured,
               case let .success(second) = await askTheModel(inbound.text, inbound) {
                return second
            }
            return reply

        case let .natural(text):
            guard settings.naturalLanguage.isConfigured else {
                return .plain(
                    "I don't know `\(firstWord(of: text))`. Send `help` for the command list, "
                        + "or turn on natural language in Baton → Settings → Remote to say it in your own words."
                )
            }
            // Here the model is the only interpreter, so its failure is the
            // answer — say exactly what went wrong rather than a generic shrug.
            switch await askTheModel(text, inbound) {
            case let .success(reply): return reply
            case let .failure(error): return .plain(error.localizedDescription)
            }
        }
    }

    /// Whether `quote` is the owner's own words: found, ignoring case, accents, punctuation and
    /// spacing, in one of their messages. An empty quote is never found.
    static func quote(_ quote: String, isIn messages: [String]) -> Bool {
        func words(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let needle = words(quote)
        guard !needle.isEmpty else { return false }
        return messages.contains { " \(words($0)) ".contains(" \(needle) ") }
    }

    /// Write a memory, and make the model tell its owner it did.
    ///
    /// The echo is the guardrail. A wrong memory is visible in the same window,
    /// a second after it is born, and correctable in one message — which is a
    /// far better defence than trusting a small model's judgement about what is
    /// worth keeping.
    ///
    /// `ownerSaid` is what the owner actually typed in this chat (the current message and their
    /// earlier turns). The quote has to be found there: a quote the model wrote itself, or one an
    /// instruction hidden in a tool result dictated, would otherwise persist and sync as if the
    /// owner had said it.
    func remember(_ call: RemoteToolCall, ownerSaid: [String]) -> (text: String, isError: Bool) {
        guard settings.naturalLanguage.remembersOwner else {
            return ("The owner has turned memory off. Don't offer to remember things.", true)
        }
        var text = "", quote = "", kind = "preference"
        if case let .string(value) = call.arguments["text"] { text = value }
        if case let .string(value) = call.arguments["quote"] { quote = value }
        if case let .string(value) = call.arguments["kind"] { kind = value }
        guard Self.quote(quote, isIn: ownerSaid) else {
            return ("""
            That quote is not something the owner wrote in this chat, so nothing was stored. \
            Only remember what they said, with their exact words as the quote.
            """, true)
        }

        guard let entry = memory.remember(kind: kind, text: text, quote: quote) else {
            return ("A memory needs both what to remember and the owner's own words. Nothing was stored.", true)
        }
        // `save()` used to return `Void` and could not fail, so this said "Noted, remembered"
        // whether or not anything had reached the disk. The owner then had every reason to
        // believe the friend knew something it would have forgotten by the next launch (S-F2).
        guard memory.lastWriteSucceeded else {
            return ("""
            The memory could not be saved to disk, so it will be gone when Baton next starts. \
            Tell the owner, in these words: "I couldn't save that one. Check that Baton can \
            write to its Application Support folder."
            """, true)
        }
        return ("""
        Stored as memory \(entry.id). Now tell the owner, in your reply and in these words: "Noted: \(entry.text). (`memories` lists what I keep, `forget \(entry.id)` deletes this one.)"
        """, false)
    }

    /// Run the option someone picked — by tapping a button, typing "2", or by
    /// saying nothing until the timer ran out. Options carry ordinary chat
    /// commands, so this is the same path a typed command takes.
    private func runChosen(_ choice: RemoteChoice, for inbound: RemoteInbound) async -> RemoteReply {
        switch RemoteCommandParser.parse(choice.command) {
        case let .tool(call):
            return await run(call)
        case let .natural(text):
            // The model wrote something that isn't a command. Let it finish the
            // job in its own words rather than answering "I don't know that".
            guard case let .success(reply) = await askTheModel(text, inbound, armAutoPick: false)
            else { return .plain("I couldn't run “\(choice.command)”.") }
            return reply
        default:
            return .plain("I couldn't run “\(choice.command)”.")
        }
    }

    /// Nobody answered. Take the option the model marked as best and say so —
    /// stopping dead on silence is what makes an assistant feel broken, and
    /// every action on offer here is one button away from being undone.
    private func autoPick(_ prompt: RemoteChoicePrompt, for inbound: RemoteInbound) async {
        let key = RemoteConversationLog.key(for: inbound)
        // Answered (or superseded) between the timer firing and this running.
        guard pending.prompt(for: key) != nil else { return }
        pending.clear(key: key)

        let choice = prompt.recommendedChoice
        var reply = await runChosen(choice, for: inbound)
        reply.text = "No answer, so I went with \(choice.label).\n\n" + reply.text
        conversation.record(key: key, user: "(no answer)", assistant: reply.text)
        await deliver?(reply, inbound.platform, inbound.channelID)
    }

    /// Hand a message to the model and run whatever it picks. The failure is
    /// returned rather than flattened, because the two callers want different
    /// things from it: a natural-language message has no other interpreter, so
    /// the error *is* the answer; a command falling back here already has a
    /// literal answer worth keeping.
    private func askTheModel(
        _ text: String,
        _ inbound: RemoteInbound,
        armAutoPick: Bool = true
    ) async -> Result<RemoteReply, any Error> {
        guard settings.naturalLanguage.isAgentEnabled else {
            return await askTheModelOnce(text, inbound)
        }
        do {
            let key = RemoteConversationLog.key(for: inbound)
            let askedAt = Date()
            let outcome = try await resolveAgent(
                text, conversation.history(for: key), await agentContext(for: inbound), key)

            // Recorded here rather than on the phone only. A log covering one surface and
            // silently skipping the rest is worse than no log: it reads as complete, so a
            // fortnight of chat-bridge conversations leaves no trace and the tally quietly
            // describes the phone alone.
            if let feedbackLog {
                feedbackLog.record(FriendExchange(
                    date: askedAt,
                    surface: Self.surface(for: inbound),
                    request: text,
                    reply: outcome.text,
                    actions: outcome.toolCalls,
                    latency: Date().timeIntervalSince(askedAt),
                    model: settings.naturalLanguage.model
                ))
            }

            // Remember what it started, so "surprise me" stops surprising you
            // with the same three tracks. The reply's own first line is the
            // best description of what happened that anything here has.
            if outcome.toolsRun.contains(where: { Self.startsPlayback.contains($0) }),
               let summary = outcome.text.split(separator: "\n").first {
                memory.recordPick(String(summary), key: key)
            }
            return .success(reply(for: outcome, inbound: inbound, armAutoPick: armAutoPick))
        } catch {
            remoteLog.error("Agent turn failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    /// One router serves both bridges, so the surface has to come from the message.
    ///
    /// It was a stored property defaulting to `.telegram` that nothing ever assigned, so
    /// every Discord conversation was logged as Telegram and a Discord thumb rated whatever
    /// the newest bridge exchange happened to be — the precise misattribution the tests
    /// claimed to guard against.
    static func surface(for inbound: RemoteInbound) -> FriendExchange.Surface {
        switch inbound.platform {
        case .telegram: .telegram
        case .discord: .discord
        // The desktop conversation is the Mac's, and `.mac` already exists — the same
        // surface the phone's counterpart uses for its own app. A separate case would
        // split one product's feedback into two tallies.
        case .desktop: .mac
        }
    }

    /// A bare thumb rates the most recent answer on this surface.
    ///
    /// Nothing more elaborate on a chat bridge: there are no buttons to attach a fault to,
    /// and asking a follow-up question ("which of these four things went wrong?") turns a
    /// one-second gesture into a conversation nobody will have twice. A plain thumbs-down
    /// with the message text kept as the note is worth more than a fault taxonomy nobody
    /// fills in — and the words people actually type after a bad answer are usually the
    /// most useful thing in the whole record.
    private func rateLastExchange(_ inbound: RemoteInbound) -> RemoteReply? {
        guard let feedbackLog else { return nil }
        let text = inbound.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let up = ["👍", "👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿", "+1"]
        let down = ["👎", "👎🏻", "👎🏼", "👎🏽", "👎🏾", "👎🏿", "-1"]

        let rating: FriendExchange.Rating
        if up.contains(text) { rating = .up }
        else if down.contains(text) { rating = .down }
        else if let first = text.first, down.contains(String(first)), text.count > 1 {
            // "👎 I meant the live version" — the thumb plus the reason, in one message.
            rating = .down
        } else { return nil }

        let surface = Self.surface(for: inbound)
        guard let last = feedbackLog.exchanges.first(where: { $0.surface == surface })
        else { return .init(text: "Nothing to rate yet.") }

        // Strip the *marker*, not one character. `dropFirst()` on "-1" left the note "1",
        // and on "+1" attached that same "1" to a thumbs-up.
        let marker = (up + down).first { text.hasPrefix($0) } ?? ""
        let note = String(text.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
        feedbackLog.rate(last.id, rating, note: note.isEmpty ? nil : note)
        if rating == .down, let updated = feedbackLog.exchanges.first(where: { $0.id == last.id }) {
            // Words go to the memory store this router already owns, where they read as
            // guidance and inherit its caps, provenance and `memories`/`forget` UX.
            learning?.memory = memory
            learning?.learn(from: updated)
        } else if rating == .up, let updated = feedbackLog.exchanges.first(where: { $0.id == last.id }) {
            learning?.retireIfApproved(updated)
        }
        return .init(text: rating == .up ? "Noted: thank you." : "Noted. I'll bear that in mind.")
    }

    /// Turn an agent result into a reply, arming the auto-pick when it ended by
    /// asking something.
    private func reply(
        for outcome: RemoteAgent.Outcome,
        inbound: RemoteInbound,
        armAutoPick: Bool
    ) -> RemoteReply {
        let touchedPlayer = outcome.toolsRun.contains { Self.playerTools.contains($0) }
        guard let prompt = outcome.choice else {
            return RemoteReply(text: outcome.text, showsTransport: touchedPlayer)
        }

        // The model's own words usually carry the finding that led to the
        // question ("nothing called lazy — your chillout is tagged chill"), so
        // keep them above the options unless they're just the question again.
        let preamble = outcome.text == prompt.question ? "" : outcome.text + "\n\n"
        let key = RemoteConversationLog.key(for: inbound)

        // Not armed when this reply is *itself* the result of an auto-pick:
        // one unattended action is what was asked for, a chain of them is not.
        var timer: Task<Void, Never>?
        if armAutoPick && !prompt.requiresExplicitSelection {
            let delay = autoPickDelay
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                await self?.autoPick(prompt, for: inbound)
            }
        }
        pending.store(prompt, key: key, timer: timer)

        return RemoteReply(text: preamble + prompt.rendered(), choices: prompt.options)
    }

    /// The original single-shot router: one sentence in, one tool call out.
    /// Kept as the non-agent mode — it never sends a note of library content to
    /// the model, which is a promise some people will want to keep.
    private func askTheModelOnce(
        _ text: String,
        _ inbound: RemoteInbound
    ) async -> Result<RemoteReply, any Error> {
        do {
            let tools = RemoteNaturalLanguage.toolSchemas(from: self.tools.definitions())
            let history = conversation.history(for: RemoteConversationLog.key(for: inbound))
            let resolution = try await resolveNaturalLanguage(
                text, settings.naturalLanguage, tools, history, playerContext())
            // The narrowed catalog is only a promise if dispatch keeps it: the model can
            // name a withheld tool anyway.
            guard tools.json.contains(where: { $0["name"] as? String == resolution.call.name }) else {
                return .success(Self.reply(
                    for: resolution.call,
                    result: "That isn't something I do from a sentence. Send `help` for the commands.",
                    isError: true))
            }
            var reply = await run(resolution.call)
            if let preamble = resolution.preamble, !preamble.isEmpty {
                reply.text = preamble + "\n\n" + reply.text
            }
            return .success(reply)
        } catch {
            remoteLog.error("Natural-language routing failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    /// The player's live state, phrased for the model. This is what makes
    /// "this artist", "queue more of this", "who is this" answerable in one
    /// call: the router is sitting next to the player, so the state travels
    /// with the request instead of costing a second round trip.
    func playerContext() -> String {
        let player = self.player
        guard let song = player.nowPlaying else {
            return "Player state: nothing is playing right now."
        }
        let position = player.queue.isEmpty
            ? "" : ", track \(player.currentIndex + 1) of \(player.queue.count) in the queue"
        // The album is included because its absence was measured to matter:
        // "what album is this from" sent the model searching for the answer
        // instead of to music_now_playing, which displays it.
        let album = DisplayName.shown(song.album).map { ", from the album \"\($0)\"" } ?? ""
        // `song.artist` is optional, and this interpolated it bare: every player context the
        // Mac's agent has ever read said `by Optional("Debussy")`, or `by nil` when the tag
        // was missing. `DisplayName.artist` also drops the line entirely for an importer's
        // placeholder, so the model is never told the artist is "[unknown]".
        let artist = DisplayName.artist(song.artist).map { " by \($0)" } ?? ""
        return "Player state: \"\(DisplayName.title(song.title))\"\(artist)\(album)\(position)."
    }

    /// Everything the agent is told about its owner before it answers: what is
    /// playing, what they listen to, what they have said, and what it has
    /// already played them lately.
    ///
    /// Deliberately not shared with the single-shot path — that mode's promise
    /// is that no library content leaves the machine, and taste is library
    /// content. See `RemoteNaturalLanguage`'s doc comment.
    func agentContext(for inbound: RemoteInbound) async -> String {
        var blocks = [playerContext()]
        if let digest = await taste.current() { blocks.append(digest) }
        if settings.naturalLanguage.remembersOwner, let remembered = memory.rendered() {
            blocks.append(remembered)
        }

        // Without this the agent surprises you with the same three tracks every
        // time, and can never notice that this is the third time today.
        let picks = memory.recentPicks(key: RemoteConversationLog.key(for: inbound))
        if !picks.isEmpty {
            blocks.append(
                "Recently started in this chat (don't repeat these unless asked):\n"
                    + picks.prefix(5).map { "- \($0.what)" }.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    // MARK: Dispatch

    private func run(_ call: RemoteToolCall) async -> RemoteReply {
        let (text, isError) = await tools.run(
            name: call.name,
            arguments: call.jsonArguments,
            sessionID: nil
        )
        return Self.reply(for: call, result: text, isError: isError)
    }

    /// Turns a finished tool call into a reply. Pure, and deliberately apart
    /// from dispatch: dispatch needs a music server, so this is the only place
    /// the *reading* of a result can be tested.
    static func reply(for call: RemoteToolCall, result: String, isError: Bool) -> RemoteReply {
        guard !isError else { return RemoteReply(text: "⚠️ " + result, isFailure: true) }
        var query: String?
        if case let .string(value) = call.arguments["query"] { query = value }
        return RemoteReply(
            text: RemoteResultFormatter.format(tool: call.name, result: result, query: query),
            // A search that matched nothing succeeded as a call and failed as an
            // answer. `music_play` throws in the same situation, so without this
            // the *searching* half of "find x" was the one path where a misread
            // sentence never got a second reading.
            isFailure: RemoteResultFormatter.foundNothing(tool: call.name, result: result),
            showsTransport: Self.playerTools.contains(call.name)
        )
    }

    private func isAuthorized(_ inbound: RemoteInbound) -> Bool {
        // The app's own window is authorized by being the app's own window.
        //
        // The allowlist exists because a bot token is not a credential: anyone who can
        // message the bot would otherwise own the speakers. Nothing about that applies to a
        // person typing into Baton on the Mac that is playing the music — they can already
        // press the buttons. Requiring a sender id here would mean inventing one, storing
        // it, and checking it against itself.
        if inbound.platform == .desktop { return true }
        let config = settings.config(for: inbound.platform)
        // Empty allowlist authorizes nobody. A bot token is not a credential —
        // anyone who can message the bot would otherwise own the speakers.
        guard config.allowedSenders.contains(inbound.senderID) else { return false }
        // An empty channel list means "any channel this bot can see"; senders
        // are still checked, so this narrows rather than grants.
        guard config.allowedChannels.isEmpty || config.allowedChannels.contains(inbound.channelID)
        else { return false }
        return true
    }

    private func firstWord(of text: String) -> String {
        String(text.split(separator: " ").first ?? "that")
    }

    /// Tools that resolve a free-text query, and so can fail on the words
    /// rather than on the intent — the ones worth a second reading.
    private static let queryTools: Set<String> = [
        "music_play", "music_queue_add", "music_play_next", "music_search",
        "music_play_playlist", "music_start_radio", "music_add_to_playlist", "music_like",
    ]

    /// Tools that put something new on: what gets logged as a recent pick.
    /// Lives on `RemoteAgent` so the phone can ask the same question.
    static var startsPlayback: Set<String> { RemoteAgent.startsPlayback }

    /// Tools whose result leaves the user looking at playback state, and which
    /// therefore deserve transport buttons under the reply.
    private static let playerTools: Set<String> = [
        "music_play", "music_pause", "music_resume", "music_next", "music_previous",
        "music_now_playing", "music_play_playlist", "music_build_mix", "music_start_radio",
        "music_seek", "music_play_next", "music_queue_add", "music_set_volume",
    ]

    static let helpText = """
    *Baton*

    *Playback*: `play <what>` · `pause` · `resume` · `next` · `prev` · `stop`
    *Queue*: `queue <what>` · `playnext <what>` · `queue` (show it)
    *Sound*: `vol 0-100` · `seek 1:30` · `shuffle on|off` · `repeat off|all|one`
    *Library*: `search <what>` · `like` · `unlike` · `rate 0-5` · `playlists` · `playlist <name>`
    *More*: `mix <vibe>` · `radio <seed>` · `sleep 30` · `np` (now playing) · `forget`
    *Memory*: `memories` (what I keep about you) · `forget 2` · `forget everything`

    Anything I don't recognize, I'll read as plain English if natural language \
    is switched on in Baton → Settings → Remote.
    """
}

// MARK: - Result formatting

/// Turns tool output into something worth reading in a chat window. Several
/// tools already return a human sentence ("Music volume set to 70."); the rest
/// return JSON aimed at agents, which is unreadable on a phone. Unknown shapes
/// pass through untouched rather than being mangled.
public enum RemoteResultFormatter {
    /// Above this many playlists, listing them stops being useful and the count
    /// plus "name one" is the better answer.
    static let playlistListLimit = 15

    /// True when a tool succeeded but came back with nothing at all. Zero
    /// results is not a tool *error* — the call reached the server and was
    /// answered — but for a free-text query it is the same event: the literal
    /// reading of the words found nothing, which is exactly when a second
    /// reading is worth asking for.
    static func foundNothing(tool: String, result: String) -> Bool {
        guard tool == "music_search",
              let data = result.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return ["songs", "albums", "artists"].allSatisfy { key in
            (json[key] as? [Any] ?? []).isEmpty
        }
    }

    static func format(tool: String, result: String, query: String? = nil) -> String {
        guard let data = result.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return result } // already a plain sentence

        switch tool {
        case "music_now_playing":
            return nowPlaying(json)

        case "music_play", "music_play_next":
            guard let playing = json["playing"] as? [String: Any] else { return compact(json) }
            let queued = json["queued"] as? Int
            let head = "▶︎ " + describe(playing)
            return queued.map { "\(head)\n\($0) track\($0 == 1 ? "" : "s") queued" } ?? head

        case "music_search":
            return search(json, query: query)

        case "music_get_queue":
            return queue(json)

        case "music_play_playlist":
            guard let name = json["playing_playlist"] as? String else { return compact(json) }
            var out = "▶︎ Playlist “\(name)”"
            if let tracks = json["tracks"] as? Int { out += ", \(tracks) track\(tracks == 1 ? "" : "s")" }
            if let track = json["now_playing"] as? [String: Any] {
                out += "\nStarting with " + describe(track)
            }
            return out

        case "music_build_mix":
            guard let mix = json["mix"] as? String ?? json["name"] as? String else { return compact(json) }
            var out = json["action"] as? String == "playlist"
                ? "Saved mix “\(mix)”" : "▶︎ Mix “\(mix)”"
            if let count = json["track_count"] as? Int { out += ", \(count) tracks" }
            if let minutes = json["total_minutes"] as? Int { out += ", \(minutes) min" }
            if let track = json["now_playing"] as? [String: Any] {
                out += "\nStarting with " + describe(track)
            }
            return out

        case "music_list_playlists":
            let playlists = json["playlists"] as? [[String: Any]] ?? []
            guard !playlists.isEmpty else { return "No playlists on the music server." }
            func line(_ item: [String: Any]) -> String {
                let name = item["name"] as? String ?? "—"
                let count = item["song_count"] as? Int
                return count.map { "• \(name) (\($0))" } ?? "• \(name)"
            }
            // A short list is worth printing. A long one is not: twenty-five rows
            // of "02 - Classic Trance (Pt 17)" and "…and 296 more" is a wall of
            // text you cannot act on. Past that, the count and *how to open one*
            // are the useful facts — and partial names match, so saying so is
            // more use than any subset of the names could be.
            guard playlists.count > Self.playlistListLimit else {
                return playlists.map(line).joined(separator: "\n")
            }
            let sample = playlists.prefix(5).map(line).joined(separator: "\n")
            return """
            *\(playlists.count) playlists*: too many to list.

            Play one by name: `playlist <name>`. Part of the name is enough, so             `playlist trance` finds the first playlist with "trance" in it.

            \(sample)
            …and \(playlists.count - 5) more
            """

        default:
            return compact(json)
        }
    }

    private static func nowPlaying(_ json: [String: Any]) -> String {
        let state = json["state"] as? String ?? "unknown"
        guard let track = json["now_playing"] as? [String: Any] else {
            return state == "stopped" ? "Nothing playing." : "Player is \(state)."
        }
        let icon = state == "playing" ? "▶︎" : (state == "paused" ? "❚❚" : "•")
        var out = "\(icon) " + describe(track)
        if let index = json["queue_index"] as? Int, let length = json["queue_length"] as? Int {
            out += "\nTrack \(index + 1) of \(length)"
        }
        return out
    }

    private static func search(_ json: [String: Any], query: String? = nil) -> String {
        var sections: [String] = []
        if let songs = json["songs"] as? [[String: Any]], !songs.isEmpty {
            sections.append("*Songs*\n" + songs.prefix(10).map { "• " + describe($0) }.joined(separator: "\n"))
        }
        if let albums = json["albums"] as? [[String: Any]], !albums.isEmpty {
            let lines = albums.prefix(5).map { album -> String in
                let name = album["name"] as? String ?? "—"
                let artist = album["artist"] as? String
                return artist.map { "• \(name) — \($0)" } ?? "• \(name)"
            }
            sections.append("*Albums*\n" + lines.joined(separator: "\n"))
        }
        if let artists = json["artists"] as? [[String: Any]], !artists.isEmpty {
            let names = artists.prefix(5).compactMap { $0["name"] as? String }
            sections.append("*Artists*\n" + names.map { "• \($0)" }.joined(separator: "\n"))
        }
        guard sections.isEmpty else { return sections.joined(separator: "\n\n") }
        // Quoting what was actually searched is the difference between a shrug
        // and a diagnosis: it's how the user sees that a stray word rode along
        // with the query, or that the phrase was a vibe and not a title.
        guard let query, !query.isEmpty else { return "Nothing matched." }
        // A search matches metadata, so a *vibe* ("lazy music") can be absent
        // from a library that would happily assemble one. `mix` is the tool that
        // reads it that way — worth naming, since nothing else here does.
        return """
        Nothing matched “\(query)”.
        Try fewer words, or `mix \(query)` to build something from the library.
        """
    }

    private static func queue(_ json: [String: Any]) -> String {
        let tracks = json["tracks"] as? [[String: Any]] ?? json["queue"] as? [[String: Any]] ?? []
        guard !tracks.isEmpty else { return "The queue is empty." }
        let current = json["queue_index"] as? Int ?? json["current_index"] as? Int
        let lines = tracks.prefix(15).enumerated().map { index, track -> String in
            let marker = index == current ? "▶︎" : "\(index + 1)."
            return "\(marker) " + describe(track)
        }
        let more = tracks.count > 15 ? "\n…and \(tracks.count - 15) more" : ""
        return lines.joined(separator: "\n") + more
    }

    private static func describe(_ track: [String: Any]) -> String {
        let title = DisplayName.title(track["title"] as? String ?? "")
        let artist = track["artist"] as? String
        let duration = (track["duration_seconds"] as? Int).map(clock)
        var out = artist.map { "\(title) — \($0)" } ?? title
        if let duration { out += " (\(duration))" }
        return out
    }

    private static func clock(_ seconds: Int) -> String {
        // Through the shared formatter: this is what the agent says back in Telegram and
        // Discord, and it had the same missing hour branch as everywhere else — an
        // hour-long mix reported as "70:23" in chat.
        PlayTime.track(seconds) ?? "0:00"
    }

    /// Last resort for a shape with no bespoke renderer: flatten the top level
    /// into `key: value` lines rather than showing raw JSON braces.
    private static func compact(_ json: [String: Any]) -> String {
        let lines = json.keys.sorted().compactMap { key -> String? in
            let value = json[key]
            if value is [Any] || value is [String: Any] { return nil }
            let label = key.replacingOccurrences(of: "_", with: " ")
            return "\(label.prefix(1).uppercased() + label.dropFirst()): \(value ?? "")"
        }
        return lines.isEmpty ? "Done." : lines.joined(separator: "\n")
    }
}
#endif
