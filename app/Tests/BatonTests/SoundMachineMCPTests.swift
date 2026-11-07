import BatonPlaybackKit
import BatonSubsonicKit
import XCTest
@testable import Baton

/// `sound_machine` with one of the person's own sounds (
/// specs/sound-machine-custom-sounds.md): started by name in `sound`, reported back by name, and
/// an unknown name answered with the sounds there are. The player runs on a throwaway defaults
/// suite and a temporary folder with a recording output, so nothing here touches the owner's
/// preferences, files or speakers.
@MainActor
final class SoundMachineMCPTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sm-mcp-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private final class RecordingOutput: SoundMachineOutput {
        var availableSounds: Set<SoundMachineSound> = SoundMachineSound.generated
        var layers: [SoundMachineLayer] = []
        func start() throws {}
        func stop() {}
        func apply(layers: [SoundMachineLayer]) { self.layers = layers }
        func setMasterGain(_ gain: Double) {}
    }

    private func machine() throws -> (SoundMachinePlayer, RecordingOutput) {
        let store = SoundMachineStore(defaults: ThrowawayDefaults.make("sound-machine-mcp"),
                                      customDirectory: folder.appendingPathComponent("Sound Machine"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("prepared.m4a")
        try Data([1, 2, 3]).write(to: file)
        _ = try store.addCustomSound(file: file, name: "Grandma's Clock", duration: 30)
        let player = SoundMachinePlayer(store: store)
        let output = RecordingOutput()
        player.makeOutput = { output }
        return (player, output)
    }

    private func call(_ args: [String: Any], _ player: SoundMachinePlayer) throws -> [String: Any] {
        let text = BatonMCPToolCatalog.soundMachine(args, machine: player)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], text)
    }

    func testStartsOneOfYourSoundsByName() throws {
        let (player, output) = try machine()
        let answer = try call(["action": "start", "sound": "grandma's clock", "minutes": 20], player)
        XCTAssertNil(answer["error"], "\(answer)")
        XCTAssertEqual(answer["playing"] as? Bool, true)
        let layers = try XCTUnwrap(answer["layers"] as? [[String: Any]])
        XCTAssertEqual(layers.first?["sound"] as? String, "custom")
        XCTAssertEqual(layers.first?["name"] as? String, "Grandma's Clock")
        XCTAssertEqual(answer["custom_sounds"] as? [String], ["Grandma's Clock"])
        XCTAssertEqual(output.layers.count, 1, "one layer reached the output")
        XCTAssertNotNil(output.layers.first?.source.customID)
    }

    func testAnUnknownNameListsYourSoundsAndStartsNothing() throws {
        let (player, _) = try machine()
        let answer = try call(["action": "start", "sound": "Grandpa's Clock"], player)
        XCTAssertEqual(answer["error"] as? String, "unknown sound Grandpa's Clock")
        XCTAssertEqual(answer["custom_sounds"] as? [String], ["Grandma's Clock"])
        XCTAssertFalse(player.isPlaying)
    }
}
