// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "BatonPlaybackKit",
    platforms: [.macOS(.v15), .iOS(.v18), .watchOS(.v11)],
    products: [.library(name: "BatonPlaybackKit", targets: ["BatonPlaybackKit"])],
    dependencies: [
        .package(path: "../BatonSubsonicModels"),
        .package(path: "../BatonSubsonicKit"),
        .package(path: "../BatonDSP"),
        .package(path: "../BatonMCPProtocol"),
    ],
    targets: [
        // Objective-C, because only Objective-C can catch an `NSException`: AVFAudio reports
        // some failures by raising, and one that unwinds through a Swift task corrupts the
        // concurrency runtime's state for the thread (Mac 0.20.16 crash, see ObjCException).
        // Here rather than in BatonSpeech so the engine, the speech player and the shared voice
        // input all reach the one copy.
        .target(name: "BatonObjCExceptions"),
        .target(
            name: "BatonPlaybackKit",
            dependencies: ["BatonSubsonicModels", "BatonSubsonicKit", "BatonDSP", "BatonMCPProtocol",
                           "BatonObjCExceptions"]
        ),
        .testTarget(
            name: "BatonPlaybackKitTests",
            dependencies: ["BatonPlaybackKit"],
            // A real MP3 (68 s, 48 kHz stereo, from the demo library) — the engine tests
            // stream it over local HTTP to prove the decode path on the load-bearing format.
            resources: [.copy("Fixtures")]
        )
    ]
)
