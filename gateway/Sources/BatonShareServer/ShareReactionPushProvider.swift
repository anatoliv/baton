import BatonAPNs
import BatonShareKit
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Injectable privileged companion component; the public executable never constructs it.
/// Credentials are supplied in memory by a separately reviewed protected loader, never argv.
actor APNsReactionPushProvider: ReactionPushProvider {
    private var signer: APNsTokenSigner
    private let topics: [String: PushEnvironment]
    private let transport: any APNsTransport
    private let clock: @Sendable () -> Date

    init(key: P256.Signing.PrivateKey, keyID: String, teamID: String,
         topics: [String: PushEnvironment], transport: any APNsTransport,
         clock: @escaping @Sendable () -> Date = { Date() }) throws {
        guard !topics.isEmpty, topics.count <= 4,
              topics.keys.allSatisfy({ $0.range(of: "^[A-Za-z0-9.-]{1,255}$", options: .regularExpression) != nil })
        else { throw APNsProviderFailure.invalid }
        self.signer = try APNsTokenSigner(key: key, keyID: keyID, teamID: teamID)
        self.topics = topics; self.transport = transport; self.clock = clock
    }

    func send(_ lease: ReactionPushLease) async throws -> ReactionPushResult {
        let milliseconds = clock().timeIntervalSince1970 * 1000
        guard milliseconds.isFinite, milliseconds >= 0, milliseconds < Double(Int64.max) else {
            throw APNsProviderFailure.invalid
        }
        let now = Int64(milliseconds)
        guard lease.deadline > now, lease.expiration > now else { return .discarded }
        guard !Task.isCancelled else { throw CancellationError() }
        guard topics[lease.topic] == lease.environment, (1 ... 1024).contains(lease.token.count),
              let id = UUID(uuidString: lease.jobID), lease.payload.count <= 4096,
              lease.collapseID.utf8.count <= 64 else { return .providerPaused }
        let host = lease.environment == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        let device = lease.token.map { String(format: "%02x", $0) }.joined()
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(device)")!)
        request.httpMethod = "POST"; request.httpBody = lease.payload
        request.setValue("bearer " + (try signer.authorization(now: now / 1000)), forHTTPHeaderField: "authorization")
        request.setValue(lease.topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(String(lease.expiration / 1000), forHTTPHeaderField: "apns-expiration")
        request.setValue(id.uuidString.lowercased(), forHTTPHeaderField: "apns-id")
        request.setValue(lease.collapseID, forHTTPHeaderField: "apns-collapse-id")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let timeout = min(20, Double(lease.deadline - now) / 1000)
        let response = try await transport.perform(request, timeout: timeout)
        // A response without actual h2 metrics is uncertain, even if its status says 200.
        guard response.negotiatedHTTP2, response.body.count <= 4096 else {
            return .retry(delayMilliseconds: 900_000)
        }
        return .classify(status: response.status, body: response.body)
    }
}

/// One externally retained dispatcher, sequential work, bounded idle polling. No Task is
/// spawned automatically by initialization; caller owns cancellation and lifecycle.
extension ReactionPushDispatcher {
    func runUntilCancelled(idleMilliseconds: UInt64 = 1000) async throws {
        guard (250 ... 60_000).contains(idleMilliseconds) else { throw APNsProviderFailure.invalid }
        guard !schedulerRunning else { throw APNsProviderFailure.invalid }
        schedulerRunning = true; defer { schedulerRunning = false }
        while !Task.isCancelled {
            if try await !runOnce() { try await Task.sleep(nanoseconds: idleMilliseconds * 1_000_000) }
        }
    }
}
