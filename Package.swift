// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "audio_monitor",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "audio_monitor",
            path: "Sources/audio_monitor",
            swiftSettings: [.unsafeFlags(["-Ounchecked", "-wmo"])],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
