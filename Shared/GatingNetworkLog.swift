#if DEBUG
import Foundation
import BatonSubsonicKit

/// Passive URL-loading observation for isolated acceptance probes only. It never handles
/// a request, changes a session or records paths, headers, keys, queries or bodies.
enum GatingNetworkLog {
    private static let lock = NSLock()
    private static var traceURL: URL? {
        guard ProcessInfo.processInfo.environment["BATON_DEBUG_GATING_NETWORK_LOG"] == "1",
              BatonStorage.isProbe else { return nil }
        return FileManager.default.temporaryDirectory.appendingPathComponent("baton-gating-network.log")
    }

    static func installIfRequested() {
        guard ProcessInfo.processInfo.environment["BATON_DEBUG_GATING_NETWORK_LOG"] == "1" else { return }
        if let url = traceURL { try? Data().write(to: url, options: .atomic) }
        let installed = URLProtocol.registerClass(GatingNetworkObserver.self)
        emit("[gating-network] installed=\(installed) coverage=URL-loading-only\n")
    }

    static func emit(_ line: String) {
        let data = Data(line.utf8)
        FileHandle.standardError.write(data)
        guard let url = traceURL else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let file = try? FileHandle(forWritingTo: url) else { return }
        defer { try? file.close() }
        do {
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } catch { /* stderr remains available; acceptance requires the actual file. */ }
    }
}

final class GatingNetworkObserver: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        if let url = request.url, let host = url.host {
            // Distinguish the permitted public resources from a service call to the same
            // host, without writing arbitrary request paths (share ids can be private).
            let route: String
            switch url.path {
            case "/supporters.json": route = "supporters"
            case "/appcast.xml": route = "appcast"
            default: route = "other"
            }
            let line = "[gating-network] \(url.scheme ?? "unknown")://\(host):\(url.port ?? (url.scheme == "https" ? 443 : 80)) route=\(route)\n"
            GatingNetworkLog.emit(line)
        }
        return false
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
}
#endif
