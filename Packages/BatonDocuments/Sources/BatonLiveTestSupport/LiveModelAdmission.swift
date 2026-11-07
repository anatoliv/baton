import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Test-only transport. Production targets do not depend on this module.
/// Admission is cooperative: it cannot preempt a generation already admitted.
public actor LiveModelAdmission {
    public static let shared = LiveModelAdmission()
    public static let trafficIdentity = "baton-live-test"
    public static let runID = "baton-live-" + UUID().uuidString.lowercased()
    private var occupied = false
    private var yielded: String?

    public struct Yield: Error, Sendable {
        public let reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    public init() {}

    public func reason() -> String? { yielded }
    public func recordYield(_ reason: String) { yielded = reason }

    /// A missing, reset or malformed gauge/counter never means idle.
    public static func idleCounters(_ text: String) throws -> [String: Double] {
        let families = [
            ["vllm:num_requests_running", "vllm:num_requests_waiting", "vllm:request_success_total"],
            ["llamacpp:requests_processing", "llamacpp:requests_deferred", "llamacpp:requests_total"],
        ]
        var samples: [String: [Double]] = [:]
        var counters: [String: Double] = [:]
        var seen: Set<String> = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            let name = String(first.prefix(while: { $0 != "{" }))
            guard families.joined().contains(name) else { continue }
            guard parts.count >= 2, let value = Double(parts[1]), value.isFinite, value >= 0 else {
                throw Yield("admission_metrics_invalid")
            }
            guard seen.insert(String(first)).inserted else { throw Yield("admission_metrics_invalid") }
            if name.hasSuffix("_total") {
                // Above 2^53 a Double cannot distinguish every request increment.
                guard value < 9_007_199_254_740_992, value.rounded(.towardZero) == value else {
                    throw Yield("admission_metrics_invalid")
                }
                counters[String(first)] = value
            }
            samples[name, default: []].append(value)
        }
        let observed = families.filter { $0.contains { samples[$0] != nil } }
        guard observed.count == 1, let family = observed.first,
              family.allSatisfy({ samples[$0]?.isEmpty == false }) else {
            throw Yield("admission_queue_unknown")
        }
        guard family.prefix(2).allSatisfy({ samples[$0]!.allSatisfy { $0 == 0 } }) else {
            throw Yield("busy_engine")
        }
        return counters
    }

    public static func labeled(_ original: URLRequest, runID: String = runID) throws -> URLRequest {
        let request = labeledHeaders(original, runID: runID)
        // Model-list/reachability reads carry the identity but generate no inference.
        guard request.httpMethod == "POST" else { return request }
        // No ASR queue signal has been qualified. Never upload audio on an LLM idle signal.
        guard request.url?.path.hasSuffix("/audio/transcriptions") != true else {
            throw Yield("admission_asr_queue_unqualified")
        }
        return try labeledBody(request)
    }

    private static func labeledHeaders(_ original: URLRequest, runID: String) -> URLRequest {
        var request = original
        request.setValue("Baton-LiveTests/1", forHTTPHeaderField: "User-Agent")
        request.setValue(trafficIdentity, forHTTPHeaderField: "X-Baton-Traffic-Class")
        request.setValue(runID, forHTTPHeaderField: "X-Baton-Test-Run")
        request.setValue(nil, forHTTPHeaderField: "X-Baton-Test-Admission")
        return request
    }

    private static func labeledBody(_ original: URLRequest) throws -> URLRequest {
        var request = original
        // URLSession may move a body into a stream before URLProtocol sees it.
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { throw Yield("admission_body_unreadable") }
                if count == 0 { break }
                body.append(buffer, count: count)
                guard body.count <= 2_097_152 else { throw Yield("admission_body_too_large") }
            }
            data = body
        }
        guard let data, var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Yield("admission_body_unreadable")
        }
        if request.url?.path.hasSuffix("/messages") == true {
            var metadata = body["metadata"] as? [String: Any] ?? [:]
            metadata["user_id"] = trafficIdentity
            body["metadata"] = metadata
        } else if request.url?.path.hasSuffix("/chat/completions") == true {
            // LiteLLM's existing end_user label covers counters AND latency histograms.
            body["user"] = trafficIdentity
        }
        if request.url?.path.hasSuffix("/api/chat") == true {
            var options = body["options"] as? [String: Any] ?? [:]
            options["num_predict"] = min(options["num_predict"] as? Int ?? 1_024, 1_024)
            body["options"] = options
        } else {
            body["max_tokens"] = min(body["max_tokens"] as? Int ?? 1_024, 1_024)
        }
        request.httpBodyStream = nil
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        request.setValue(nil, forHTTPHeaderField: "Content-Length")
        return request
    }

    /// Two idle samples, separated by quiet time, before EVERY POST. No queueing,
    /// retry, customer cancellation, or success inference after an unknown completion.
    public func send(
        _ request: URLRequest,
        metrics: @Sendable () async throws -> String,
        quiet: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        if let yielded { throw Yield(yielded) }
        guard !occupied else { throw Yield("busy_live_test") }
        occupied = true
        defer { occupied = false }
        do {
            let before = try Self.idleCounters(try await metrics())
            try await quiet()
            let after = try Self.idleCounters(try await metrics())
            guard before == after else { throw Yield("busy_recent_requests_or_counter_reset") }
        } catch {
            let reason = (error as? Yield)?.reason ?? "admission_metrics_unavailable"
            yielded = reason
            throw Yield(reason)
        }
        let labeled = try Self.labeled(request)
        let start = Date()
        do {
            let result = try await transport(labeled)
            Self.receipt(start: start, outcome: "HTTP", status: (result.1 as? HTTPURLResponse)?.statusCode,
                         destination: labeled.url)
            if (result.1 as? HTTPURLResponse)?.statusCode == 429 { yielded = "provider_rate_limited" }
            return result
        } catch {
            yielded = "completion_unknown_no_retry"
            Self.receipt(start: start, outcome: "UNKNOWN", status: nil, destination: labeled.url)
            throw Yield("completion_unknown_no_retry")
        }
    }

    private static func receipt(start: Date, outcome: String, status: Int?, destination: URL?) {
        var row: [String: Any] = ["kind": trafficIdentity, "run_id": runID,
            "source_epoch": "baton-live-admission-v1",
            "target_host": destination?.host ?? "unknown",
            "target_port": destination?.port ?? (destination?.scheme == "https" ? 443 : 80),
            "started_at": start.ISO8601Format(.init(includingFractionalSeconds: true)),
            "finished_at": Date().ISO8601Format(.init(includingFractionalSeconds: true)),
            "outcome": outcome]
        if let status { row["http_status"] = status }
        if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) { print("LIVE_TEST_RECEIPT " + line) }
    }

    /// Configure only a dedicated test session. An absent metrics URL fails closed.
    public static func session(metricsURL: String?) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveTestProtocol.self]
        config.httpAdditionalHeaders = ["X-Baton-Test-Run": runID,
            "X-Baton-Test-Admission": metricsURL ?? "unconfigured"]
        return URLSession(configuration: config)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

private final class LiveTestProtocol: URLProtocol, @unchecked Sendable {
    private var work: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Baton-Test-Run") != nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        work = Task {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 25
            let network = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
            defer { network.invalidateAndCancel() }
            do {
                if request.httpMethod != "POST" {
                    let result = try await network.data(for: LiveModelAdmission.labeled(request))
                    client?.urlProtocol(self, didReceive: result.1, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: result.0)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                guard request.url?.path.hasSuffix("/audio/transcriptions") != true else {
                    throw LiveModelAdmission.Yield("admission_asr_queue_unqualified")
                }
                guard let raw = request.value(forHTTPHeaderField: "X-Baton-Test-Admission"),
                      let url = URL(string: raw), ["http", "https"].contains(url.scheme),
                      url.host != nil, url.user == nil, url.password == nil else {
                    throw LiveModelAdmission.Yield("admission_metrics_unconfigured")
                }
                var outgoing = request
                outgoing.timeoutInterval = min(outgoing.timeoutInterval, 20)
                let result = try await LiveModelAdmission.shared.send(outgoing, metrics: {
                    var probe = URLRequest(url: url)
                    probe.timeoutInterval = 3
                    probe.setValue("Baton-LiveTests/1", forHTTPHeaderField: "User-Agent")
                    let (data, response) = try await network.data(for: LiveModelAdmission.labeled(probe))
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          data.count <= 4_194_304, let text = String(data: data, encoding: .utf8) else {
                        throw LiveModelAdmission.Yield("admission_metrics_unavailable")
                    }
                    return text
                }, transport: { try await network.data(for: $0) })
                client?.urlProtocol(self, didReceive: result.1, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: result.0)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                // HTTP 429 travels through existing clients without a transport retry.
                // Only this dedicated test session sees the synthetic refusal.
                let reason = (error as? LiveModelAdmission.Yield)?.reason ?? "admission_unavailable"
                if reason != "admission_metrics_unconfigured" {
                    await LiveModelAdmission.shared.recordYield(reason)
                }
                let data = try! JSONSerialization.data(withJSONObject: ["error": ["message": reason]])
                let response = HTTPURLResponse(url: request.url!, statusCode: 429,
                                               httpVersion: nil, headerFields: nil)!
                print("LIVE_TEST_SKIP " + reason)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
    override func stopLoading() { work?.cancel() }
}
