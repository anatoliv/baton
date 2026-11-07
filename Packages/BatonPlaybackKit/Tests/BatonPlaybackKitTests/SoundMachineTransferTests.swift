import Foundation
import XCTest
@testable import BatonPlaybackKit
import BatonSubsonicKit

/// The person's own Sound Machine sounds stay on the device that added them (
/// specs/sound-machine-custom-sounds.md): their list never leaves in a settings export or a
/// pairing, an import cannot replace the receiver's list, and layers of sounds the receiver does
/// not have, carried inside the main Sound Machine settings, are dropped there.
@MainActor
final class SoundMachineTransferTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sm-transfer-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func store(_ defaults: UserDefaults, _ name: String) -> SoundMachineStore {
        SoundMachineStore(defaults: defaults, customDirectory: folder.appendingPathComponent(name))
    }

    /// A sender with one sound of its own, in a saved mix and in what plays.
    private func sender() throws -> (UserDefaults, SoundMachineCustomSound) {
        let defaults = ThrowawayDefaults.make("sm-transfer-sender")
        let sending = store(defaults, "sender")
        let file = folder.appendingPathComponent("prepared.m4a")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)
        let clock = try sending.addCustomSound(file: file, name: "Grandma's Clock", duration: 30)
        _ = sending.saveMix(name: "Night", layers: [SoundMachineLayer(sound: .rain), SoundMachineLayer(source: clock.source)])
        _ = sending.saveMix(name: "Tick", layers: [SoundMachineLayer(source: clock.source)])
        sending.remember(layers: [SoundMachineLayer(source: clock.source)])
        return (defaults, clock)
    }

    func testAnExportNeverCarriesTheListOfYourSounds() throws {
        let (defaults, _) = try sender()
        for includeSecrets in [false, true] {
            let result = try SettingsTransfer.makeExport(includeSecrets: includeSecrets, passphrase: includeSecrets ? "synthetic" : nil,
                                                         defaults: defaults, documentsIn: SettingsTransfer.documentsDirectory())
            let receiver = ThrowawayDefaults.make("sm-transfer-receiver")
            _ = try SettingsTransfer.applyImport(result.data, passphrase: includeSecrets ? "synthetic" : nil,
                                                 defaults: receiver, documentsIn: SettingsTransfer.documentsDirectory())
            XCTAssertNil(receiver.data(forKey: SoundMachineStore.customStorageKey),
                         "the list stays on the sender (secrets: \(includeSecrets))")
        }
    }

    /// A file that names the list anyway (hand-made, or from a build that exported it) does not
    /// replace the receiver's own sounds.
    func testAnImportCannotReplaceTheReceiversSounds() throws {
        let receiverDefaults = ThrowawayDefaults.make("sm-transfer-receiver")
        let receiving = store(receiverDefaults, "receiver")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let mine = folder.appendingPathComponent("mine.m4a")
        try Data([4]).write(to: mine)
        _ = try receiving.addCustomSound(file: mine, name: "Fan Upstairs", duration: 40)
        let ownList = try XCTUnwrap(receiverDefaults.data(forKey: SoundMachineStore.customStorageKey))

        let foreign = try JSONEncoder().encode([SoundMachineCustomSound(name: "Not Mine", fileName: "x.m4a", duration: 30)])
        let envelope: [String: Any] = ["app": "baton", "schemaVersion": 1,
                                       "preferences": [SoundMachineStore.customStorageKey: foreign]]
        let inner = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
        let file = try JSONSerialization.data(withJSONObject: ["format": "baton-settings", "version": 1, "encrypted": false,
                                                               "payload": inner.base64EncodedString()])
        _ = try SettingsTransfer.applyImport(file, passphrase: nil, defaults: receiverDefaults, documentsIn: SettingsTransfer.documentsDirectory())
        XCTAssertEqual(receiverDefaults.data(forKey: SoundMachineStore.customStorageKey), ownList)
        XCTAssertEqual(store(receiverDefaults, "receiver").customSounds.map(\.name), ["Fan Upstairs"])
    }

    /// The main settings still travel, saved mixes included. A mix's layer of a sound the
    /// receiver does not have is dropped there, the rest of the mix kept, and a mix of nothing
    /// else goes: no silent "File missing" layers.
    func testLayersOfSoundsTheReceiverLacksAreDropped() throws {
        let (defaults, _) = try sender()
        let result = try SettingsTransfer.makeExport(includeSecrets: false, passphrase: nil, defaults: defaults,
                                                     documentsIn: SettingsTransfer.documentsDirectory())
        let receiverDefaults = ThrowawayDefaults.make("sm-transfer-receiver")
        _ = try SettingsTransfer.applyImport(result.data, passphrase: nil, defaults: receiverDefaults,
                                             documentsIn: SettingsTransfer.documentsDirectory())
        let received = store(receiverDefaults, "receiver")
        XCTAssertEqual(received.mixes.map(\.name), ["Night"])
        XCTAssertEqual(received.mixes.first?.layers.map(\.sound), [.rain])
        XCTAssertEqual(received.layers.map(\.sound), [.pink])
        XCTAssertTrue(received.customSounds.isEmpty)
    }
}
