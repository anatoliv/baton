import Foundation

private let scanLog = Logger(subsystem: "io.tonebox.baton", category: "NavidromeScan")

/// Whether the music server is scanning its folder, and how many files it has counted.
public struct NavidromeScanStatus: Equatable, Sendable {
    public var scanning: Bool
    public var count: Int?

    public init(scanning: Bool, count: Int? = nil) {
        self.scanning = scanning
        self.count = count
    }
}

extension NavidromeClient {
    /// Subsonic `getScanStatus`. Add music (`specs/add-music.md`) waits on this after the Baton
    /// server has asked for a scan, before it looks for the new track.
    public func getScanStatus() async throws -> NavidromeScanStatus {
        let response = try await performEnvelope("getScanStatus.view", retry: true,
                                                 as: ScanSubsonicEnvelope.self, log: scanLog)
        return NavidromeScanStatus(scanning: response.scanStatus?.scanning ?? false, count: response.scanStatus?.count)
    }
}

public struct ScanSubsonicEnvelope: SubsonicEnvelopeWire {
    public let response: ScanSubsonicResponse
    enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
}

public struct ScanSubsonicResponse: SubsonicResponseWire {
    public let status: String
    public let error: SubsonicWireError?
    public let scanStatus: ScanStatusWire?
}

public struct ScanStatusWire: Decodable {
    public let scanning: Bool?
    public let count: Int?
}
