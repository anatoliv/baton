import XCTest
import BatonLiveTestSupport
@testable import Baton
@testable import BatonAgentKit

/// Live agent checks against a real model endpoint. **Skipped unless configured**,
/// so the normal suite stays offline, deterministic, and free.
///
/// The scripted tests in `RemoteAgentTests` prove Baton's control flow. They
/// cannot prove the two things that only a real provider can answer: that the
/// request body is one it accepts, and that a *multi-turn* transcript carrying
/// tool calls and their results survives the round trip. Those fail loudly in
/// production and silently in unit tests, which is the worst combination.
///
/// Enable it by writing `~/.baton-live-agent.json`, then deleting it afterwards:
///
///     umask 077 && cat > ~/.baton-live-agent.json <<EOF
///     {"base":"http://127.0.0.1:8000/v1","model":"chat",
///      "key":"$(security find-generic-password -s io.tonebox.secrets -a baton.remote.nl.apiKey -w)"}
///     EOF
///     ./scripts/test.sh -only-testing:BatonTests/RemoteAgentLiveTests
///     rm -f ~/.baton-live-agent.json
///
/// A file rather than an environment variable for two reasons: environment
/// variables do not reach an app-hosted test process (neither a plain `export`
/// nor Xcode's `TEST_RUNNER_` prefix, which is for UI-test runners), and a key
/// passed on a command line is visible in `ps` to anyone on the machine.
@MainActor
final class RemoteAgentLiveTests: XCTestCase {
    static var modelSession = LiveModelAdmission.session(metricsURL: nil)

    static func turn(config: RemoteControlSettings.NaturalLanguageConfig,
                     playerContext: String?) -> RemoteAgent.Turn {
        { messages, tools in
            try await guardedRequestTurn(messages, tools: tools, config: config,
                playerContext: playerContext,
                forceTool: RemoteAgent.forcesFirstToolCall && messages.last?.role == "user",
                session: modelSession)
        }
    }

    static func guardedRequestTurn(_ messages: [RemoteAgentMessage], tools: RemoteToolSchemas,
                                   config: RemoteControlSettings.NaturalLanguageConfig,
                                   playerContext: String?, forceTool: Bool,
                                   session: URLSession) async throws -> RemoteAgentStep {
        do {
            return try await RemoteAgent.requestTurn(messages, tools: tools, config: config,
                playerContext: playerContext, forceTool: forceTool, session: session)
        } catch {
            try skipIfRateLimited(error)
            throw error
        }
    }

    private struct Live {
        var config: RemoteControlSettings.NaturalLanguageConfig
    }

    /// Shared with `RemoteAgentConversationEval`, which needs the same opt-in.
    static func liveConfig() throws -> RemoteControlSettings.NaturalLanguageConfig {
        let path = NSHomeDirectory() + "/.baton-live-agent.json"
        try XCTSkipIf(
            !FileManager.default.fileExists(atPath: path),
            "live model not configured — see RemoteAgentLiveTests' doc comment"
        )
        guard let data = FileManager.default.contents(atPath: path),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let base = json["base"], let key = json["key"]
        else { throw XCTSkip("live config at \(path) is unreadable or missing base/key") }

        var config = RemoteControlSettings.NaturalLanguageConfig()
        config.isEnabled = true
        config.isAgentEnabled = true
        config.baseURL = base
        config.apiKey = key
        config.model = json["model"] ?? "chat"
        config.provider = (json["provider"] == "anthropic") ? .anthropic : .openAICompatible

        // Opting in is not the same as the provider being up. The config file often points
        // at a model on the LAN, and when that box is asleep every message fails: the eval
        // scored 114 wrong out of 109 and the release gate refused to publish, reporting
        // "more than 20% of ordinary messages did the wrong thing" about an agent nobody
        // had touched. An unreachable provider means *not measurable*, not broken — so it
        // skips, the way a missing config already did.
        modelSession.invalidateAndCancel()
        modelSession = LiveModelAdmission.session(metricsURL: json["admissionMetricsURL"])
        try skipUnlessReachable(base)
        try skipUnlessServing(base: base, key: key, model: config.model)
        return config
    }

    /// A quota refusal during a live run cannot measure agent behavior. Stop rather
    /// than hammering the provider and counting unavailable replies as wrong actions.
    /// Other provider errors still fail normally; no response body reaches the skip.
    static func skipIfRateLimited(_ error: Error) throws {
        if error is XCTSkip { throw error }
        if let failure = error as? RemoteNaturalLanguage.Failure,
           case .http(status: 429, body: _) = failure {
            throw XCTSkip("live test yielded (busy/unknown admission or HTTP 429); conversation quality was not measured")
        }
    }

    /// Skips the test unless something answers at `base`.
    ///
    /// Deliberately cheap and permissive: any HTTP response at all counts, including 401
    /// or 404, because this is asking "is there a server there", not "are the credentials
    /// good". A wrong key should fail the test loudly; a sleeping host should not.
    private static func skipUnlessReachable(_ base: String) throws {
        guard let url = URL(string: base) else { throw XCTSkip("live base URL is not a URL: \(base)") }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request = try LiveModelAdmission.labeled(request)
        request.timeoutInterval = 5

        let semaphore = DispatchSemaphore(value: 0)
        var reachable = false
        var failureReason = "no HTTP response"
        URLSession.shared.dataTask(with: request) { _, response, error in
            reachable = response != nil
            if let error = error as NSError? { failureReason = "\(error.domain) \(error.code)" }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 8)

        try XCTSkipIf(!reachable, "live provider readiness unavailable (\(failureReason)) — skipping rather than reporting a broken agent")
    }

    /// Skips unless the model can actually answer.
    ///
    /// Reachable is not the same as ready, and the difference cost a release. The LAN box
    /// woke partway through the gate, so its port answered — 401 counts, by design above —
    /// while vLLM was still loading weights and could serve nothing. The eval ran anyway
    /// and scored 53 wrong out of 114 against a threshold of 22, and `publish.sh` refused
    /// to package 0.16.3, reporting "more than 20% of ordinary messages did the wrong
    /// thing" about an agent whose code hadn't changed since the previous release.
    ///
    /// So this asks the only question that matters: answer one trivial prompt. A host
    /// that can't is *not measurable*, which is a skip, not a failure.
    private static func skipUnlessServing(base: String, key: String, model: String) throws {
        guard let url = URL(string: base.hasSuffix("/") ? base + "chat/completions"
                                                        : base + "/chat/completions")
        else { throw XCTSkip("live base URL is not a URL: \(base)") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30          // a model still loading is slow, not absent
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [["role": "user", "content": "hi"]],
            "max_tokens": 1,
        ])

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serving = false
        nonisolated(unsafe) var yielded = false
        modelSession.dataTask(with: request) { data, response, _ in
            yielded = (response as? HTTPURLResponse)?.statusCode == 429
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                serving = json["choices"] != nil
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 35)

        try XCTSkipIf(yielded, "live test yielded to app traffic or unknown admission; no quality measurement")
        try XCTSkipIf(!serving,
                      "live provider is up but not serving \(model) yet (still loading?) — "
                      + "skipping rather than reporting a broken agent")
    }

    private func live() throws -> Live {
        Live(config: try Self.liveConfig())
    }

    /// A stand-in for the real library that reproduces the exact bug this work
    /// exists to fix: the literal words find nothing, and the same music is
    /// there under a different name. Real genre names, taken from a real
    /// library, so the model faces the problem it will actually face.
    private func libraryToolRunner(
        record: @escaping @MainActor (RemoteToolCall) -> Void
    ) -> RemoteAgent.ToolRunner {
        { call in
            record(call)
            switch call.name {
            case "music_search":
                guard case let .string(query)? = call.arguments["query"] else { return ("{}", false) }
                let q = query.lowercased()
                if q.contains("chill") || q.contains("lounge") || q.contains("ambient") || q.contains("relax") {
                    return (#"""
                    {"songs":[{"id":"s1","title":"Deep Rooftop Chillout","artist":"Unknown","duration_seconds":11168},
                    {"id":"s2","title":"RELAX LOUNGE CHILLOUT","artist":"Unknown","duration_seconds":23845}],
                    "albums":[],"artists":[]}
                    """#, false)
                }
                return (#"{"songs":[],"albums":[],"artists":[]}"#, false)
            case "music_list_genres":
                return (#"""
                {"genres":[{"name":"Music","song_count":5487},{"name":"Trance","song_count":107},
                {"name":"Electronic","song_count":105},{"name":"Gothic","song_count":68},
                {"name":"New Wave","song_count":68},{"name":"Eurodance","song_count":40},
                {"name":"House","song_count":38},{"name":"Ambient","song_count":22}]}
                """#, false)
            case "music_liked":
                return (#"{"songs":[{"id":"l1","title":"Evermore (Original Mix)","artist":"DIDO","rating":5}],"total_liked_songs":65}"#, false)
            case "music_play", "music_build_mix", "music_queue_add", "music_start_radio":
                return (#"{"playing":{"title":"Deep Rooftop Chillout","artist":"Unknown"},"queued":2}"#, false)
            default:
                return ("{}", false)
            }
        }
    }

    /// The headline case, end to end against a real model: the literal search
    /// finds nothing, and the agent has to notice and recover instead of
    /// reporting failure.
    func testItRecoversFromAnEmptySearchAgainstARealModel() async throws {
        let live = try live()
        // A live model is sampled, not deterministic: it occasionally searches
        // several ways and then narrates instead of playing. One sample is not
        // evidence of a regression — three consecutive failures are. Attempts
        // stop at the first success, so a healthy run costs exactly one call.
        var lastFailure: String?
        for attempt in 1 ... 3 {
            if let failure = try await attemptEmptySearchRecovery(live) {
                lastFailure = failure
                print("LIVE RETRY \(attempt)/3 — \(failure)")
                continue
            }
            return
        }
        XCTFail("three consecutive live attempts failed — \(lastFailure ?? "unknown")")
    }

    func testLibraryQuestionsDoNotBecomePlaybackAgainstARealModel() async throws {
        let live = try live()
        let playbackTools: Set<String> = ["music_play", "music_build_mix", "music_start_radio",
                                          "music_queue_add", "music_play_playlist", "music_resume"]
        for message in ["find lazy music", "what's playing?"] {
            var calls: [RemoteToolCall] = []
            let outcome = try await RemoteAgent.run(
                message: message, history: [], playerContext: "Player state: nothing is playing.",
                config: live.config,
                tools: RemoteAgent.toolSchemas(definitions: BatonMCPToolCatalog.definitions()),
                runTool: libraryToolRunner { calls.append($0) },
                turn: Self.turn(config: live.config, playerContext: "Player state: nothing is playing.")
            )
            XCTAssertFalse(calls.contains { playbackTools.contains($0.name) }, message)
            if let choice = outcome.choice {
                for option in choice.options {
                    if case let .tool(call) = RemoteCommandParser.parse(option.command) {
                        XCTAssertFalse(playbackTools.contains(call.name), "a question must not offer automatic playback")
                    }
                }
            }
            XCTAssertFalse(outcome.text.isEmpty)
        }
    }

    /// One sample of the recovery scenario. Returns nil on success, or the
    /// reason it fell short. Only genuinely nondeterministic expectations are
    /// returned as retryable; the mechanical ones still assert immediately,
    /// because a broken transcript is broken every time.
    private func attemptEmptySearchRecovery(
        _ live: Live
    ) async throws -> String? {
        var calls: [RemoteToolCall] = []

        let outcome = try await RemoteAgent.run(
            message: "find lazy music and play",
            history: [],
            playerContext: "Player state: nothing is playing right now.",
            config: live.config,
            tools: RemoteAgent.toolSchemas(definitions: BatonMCPToolCatalog.definitions()),
            runTool: libraryToolRunner { calls.append($0) },
            turn: Self.turn(config: live.config, playerContext: "Player state: nothing is playing right now.")
        )

        let trace = calls.map { call -> String in
            let arguments = call.arguments
                .map { "\($0.key)=\($0.value)" }
                .sorted().joined(separator: ",")
            return "\(call.name)(\(arguments))"
        }
        print("LIVE TRACE: \(trace.joined(separator: " → "))")
        print("LIVE REPLY: \(outcome.text)")
        if let choice = outcome.choice {
            print("LIVE ASKED: \(choice.rendered())")
        }

        // The mechanics, which are what this test can assert deterministically:
        // a real provider accepted a multi-turn transcript carrying tool calls
        // and their results, and the loop came back with something to say.
        // These are not retryable — a malformed request fails identically.
        XCTAssertFalse(outcome.text.isEmpty, "must always answer")
        XCTAssertFalse(calls.isEmpty, "an agent that calls nothing has not looked")

        // The behaviour under test. A search for the literal words is fine —
        // giving up after it is the bug. Either it found the music another way
        // or it asked; both beat "Nothing matched."
        let searched = calls.filter { $0.name == "music_search" }
        if searched.count == 1, calls.count == 1 {
            return "gave up after one empty search — the whole point was not to"
        }

        // "find lazy music **and play**" is a request to hear something. An
        // answer that describes playing without playing is the failure this
        // caught live, and it reads as success to anyone not watching the
        // speakers.
        let acted = calls.contains { ["music_play", "music_build_mix", "music_start_radio",
                                      "music_queue_add", "music_play_playlist"].contains($0.name) }
        guard acted || outcome.choice != nil else {
            return "promised playback without playing: \(trace)"
        }
        return nil
    }

    /// Multi-turn is the part a single-shot request never exercises: turn two
    /// must carry turn one's tool call *and* its result, in the dialect's exact
    /// shape, or the provider rejects the whole conversation.
    func testARealProviderAcceptsATranscriptCarryingToolResults() async throws {
        let live = try live()
        var turns = 0

        _ = try await RemoteAgent.run(
            message: "what genres do I have?",
            history: [
                .init(role: "user", text: "hello"),
                .init(role: "assistant", text: "Ready when you are."),
            ],
            playerContext: "Player state: nothing is playing right now.",
            config: live.config,
            tools: RemoteAgent.toolSchemas(definitions: BatonMCPToolCatalog.definitions()),
            runTool: libraryToolRunner { _ in },
            turn: { messages, tools in
                turns += 1
                // Real round trip, with whatever transcript the loop has built.
                // Mirror production: the first turn forces a tool call. Without
                // that this can answer text-only, which sends the loop down the
                // follow-through path and never builds the transcript under test.
                let step = try await Self.guardedRequestTurn(
                    messages, tools: tools, config: live.config,
                    playerContext: "Player state: nothing is playing right now.",
                    forceTool: messages.last?.role == "user",
                    session: Self.modelSession
                )
                if turns > 1 {
                    // Getting here at all proves the provider accepted a
                    // transcript containing tool_use + tool_result blocks.
                    XCTAssertTrue(
                        messages.contains { $0.role == "tool_results" },
                        "the second turn must carry results"
                    )
                }
                return step
            }
        )
        XCTAssertGreaterThan(turns, 0)
    }
}
