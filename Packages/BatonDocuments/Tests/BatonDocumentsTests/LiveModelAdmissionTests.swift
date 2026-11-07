import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import BatonLiveTestSupport

final class LiveModelAdmissionTests: XCTestCase, @unchecked Sendable {
    private static let idle = """
    vllm:num_requests_running{model_name="fixture"} 0
    vllm:num_requests_waiting{model_name="fixture"} 0
    vllm:request_success_total{model_name="fixture",finished_reason="stop"} 7
    """

    private static func request(_ path: String = "/v1/chat/completions") -> URLRequest {
        var request = URLRequest(url: URL(string: "http://fixture.invalid" + path)!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"model":"fixture","messages":[],"max_tokens":17}"#.utf8)
        request.setValue("do-not-forward", forHTTPHeaderField: "X-Baton-Test-Admission")
        return request
    }

    private actor Fixture {
        var samples: [String]
        var requests: [URLRequest] = []
        var fail = false
        init(_ samples: [String], fail: Bool = false) { self.samples = samples; self.fail = fail }
        func metrics() -> String { samples.count > 1 ? samples.removeFirst() : samples[0] }
        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            if fail { throw URLError(.timedOut) }
            return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                                                   httpVersion: nil, headerFields: nil)!)
        }
        func count() -> Int { requests.count }
        func first() -> URLRequest? { requests.first }
    }

    private func send(_ guarder: LiveModelAdmission, _ fixture: Fixture) async throws {
        _ = try await guarder.send(Self.request(), metrics: { await fixture.metrics() }, quiet: {},
                                  transport: { try await fixture.send($0) })
    }

    func testBusyMissingMalformedAndNonfiniteMetricsSendNothing() async throws {
        for metrics in [Self.idle.replacingOccurrences(of: "running{model_name=\"fixture\"} 0", with: "running{model_name=\"fixture\"} 1"),
                        "", Self.idle.replacingOccurrences(of: "} 0", with: "} NaN"),
                        Self.idle.replacingOccurrences(of: "waiting", with: "missing"),
                        Self.idle + "\nvllm:num_requests_running{model_name=\"fixture\",engine=\"1\"}",
                        Self.idle + "\nllamacpp:requests_processing 1\nllamacpp:requests_deferred 0\nllamacpp:requests_total 1",
                        Self.idle.replacingOccurrences(of: "} 7", with: "} 1e308")
                            + "\nvllm:request_success_total{finished_reason=\"length\"} 1e308"] {
            let fixture = Fixture([metrics])
            do { try await send(LiveModelAdmission(), fixture); XCTFail("must yield") }
            catch is LiveModelAdmission.Yield {}
            let count = await fixture.count()
            XCTAssertEqual(count, 0)
        }
    }

    func testTrafficArrivingDuringQuietIntervalAndCounterResetYield() async throws {
        for counter in ["8", "6"] {
            let fixture = Fixture([Self.idle, Self.idle.replacingOccurrences(of: "} 7", with: "} " + counter)])
            do { try await send(LiveModelAdmission(), fixture); XCTFail("must yield") }
            catch let error as LiveModelAdmission.Yield { XCTAssertEqual(error.reason, "busy_recent_requests_or_counter_reset") }
            let count = await fixture.count()
            XCTAssertEqual(count, 0)
        }
        let first = Self.idle + "\nvllm:request_success_total{finished_reason=\"length\"} 1"
        let second = Self.idle.replacingOccurrences(of: "} 7", with: "} 8")
            + "\nvllm:request_success_total{finished_reason=\"length\"} 0"
        let fixture = Fixture([first, second])
        do { try await send(LiveModelAdmission(), fixture); XCTFail("equal aggregate must not hide a reset") }
        catch is LiveModelAdmission.Yield {}
        let count = await fixture.count()
        XCTAssertEqual(count, 0)
    }

    func testAdmissionIsRepeatedBetweenTurnsAndYieldIsLatched() async throws {
        let fixture = Fixture([Self.idle, Self.idle, Self.idle.replacingOccurrences(of: "} 0", with: "} 1"), Self.idle])
        let guarder = LiveModelAdmission()
        try await send(guarder, fixture)
        for _ in 0..<2 {
            do { try await send(guarder, fixture); XCTFail("must stop after yield") }
            catch is LiveModelAdmission.Yield {}
        }
        let count = await fixture.count()
        XCTAssertEqual(count, 1, "neither the next turn nor another case may bypass the yield")
    }

    func testTimeoutIsUnknownAndNeverReplayed() async throws {
        let fixture = Fixture([Self.idle], fail: true)
        let guarder = LiveModelAdmission()
        for _ in 0..<2 {
            do { try await send(guarder, fixture); XCTFail("must stop") }
            catch let error as LiveModelAdmission.Yield { XCTAssertEqual(error.reason, "completion_unknown_no_retry") }
        }
        let count = await fixture.count()
        XCTAssertEqual(count, 1)
    }

    func testLabelsCoverHeadersBodyAndPreserveTheOriginalRequest() async throws {
        let fixture = Fixture([Self.idle])
        try await send(LiveModelAdmission(), fixture)
        let captured = await fixture.first()
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Baton-LiveTests/1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Baton-Traffic-Class"), "baton-live-test")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Baton-Test-Run"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Baton-Test-Admission"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["user"] as? String, "baton-live-test")
        XCTAssertEqual(body["max_tokens"] as? Int, 17)
        let original = Self.request()
        XCTAssertNil(original.value(forHTTPHeaderField: "X-Baton-Traffic-Class"))
        let originalBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(original.httpBody)) as? [String: Any])
        XCTAssertNil(originalBody["user"])
        let anthropic = try LiveModelAdmission.labeled(Self.request("/v1/messages"))
        let other = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(anthropic.httpBody)) as? [String: Any])
        XCTAssertEqual((other["metadata"] as? [String: String])?["user_id"], "baton-live-test")
    }

    func testConfiguredSessionFailsClosedWithoutMetrics() async throws {
        let session = LiveModelAdmission.session(metricsURL: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: Self.request())
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 429)
        // fixture.invalid cannot answer: 429 proves URLProtocol intercepted the real session.
    }

    func testASRDoesNotUseAnLLMIdleSignalAndGETRemainsLabeled() throws {
        XCTAssertThrowsError(try LiveModelAdmission.labeled(Self.request("/v1/audio/transcriptions"))) {
            XCTAssertEqual(($0 as? LiveModelAdmission.Yield)?.reason, "admission_asr_queue_unqualified")
        }
        var read = Self.request("/v1/models")
        read.httpMethod = "GET"
        read.httpBody = nil
        let labeled = try LiveModelAdmission.labeled(read)
        XCTAssertEqual(labeled.value(forHTTPHeaderField: "X-Baton-Traffic-Class"), "baton-live-test")
        XCTAssertNil(labeled.httpBody)
        XCTAssertNil(labeled.value(forHTTPHeaderField: "X-Baton-Test-Admission"))
    }

    /// Optional owned loopback wire fixture, never a model endpoint. See docs/live-model-tests.md.
    func testLoopbackWireFixtureLabelsAndYieldsBetweenRequests() async throws {
        guard let raw = ProcessInfo.processInfo.environment["BATON_ADMISSION_WIRE_FIXTURE"],
              let base = URL(string: raw), base.scheme == "http", base.host == "127.0.0.1",
              base.port != nil else { throw XCTSkip("owned loopback wire fixture not running") }
        let session = LiveModelAdmission.session(metricsURL: base.appendingPathComponent("metrics").absoluteString)
        defer { session.invalidateAndCancel() }
        var request = Self.request()
        request.url = base.appendingPathComponent("v1/chat/completions")
        request.setValue(nil, forHTTPHeaderField: "X-Baton-Test-Admission")
        let (data, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["user"] as? String, "baton-live-test")
        XCTAssertEqual(body["agent"] as? String, "Baton-LiveTests/1")
        XCTAssertEqual(body["class"] as? String, "baton-live-test")
        XCTAssertEqual(body["run"] as? String, LiveModelAdmission.runID)
        XCTAssertEqual(body["admission_leaked"] as? Bool, false)
        // Only this synthetic fixture exposes the switch; no app or model is contacted.
        _ = try await URLSession.shared.data(from: base.appendingPathComponent("busy"))
        for _ in 0..<2 {
            let (_, refused) = try await session.data(for: request)
            XCTAssertEqual((refused as? HTTPURLResponse)?.statusCode, 429)
        }
        let (stats, _) = try await URLSession.shared.data(from: base.appendingPathComponent("stats"))
        let counts = try XCTUnwrap(JSONSerialization.jsonObject(with: stats) as? [String: Int])
        XCTAssertEqual(counts["posts"], 1)
    }
}
