// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AudioMonitor",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "AudioMonitor",
            path: "Sources/AudioMonitor",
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
