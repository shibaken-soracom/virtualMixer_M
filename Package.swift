// swift-tools-version: 6.0
import PackageDescription

// vmixer — macOS virtual audio mixer CLI.
//
// A native reimplementation of the Windows tool in ../windows. Captures system (output)
// audio via Core Audio process taps + microphone/line inputs, mixes them with per-input
// volume, and records / monitors the mix.
//
// macOS 14.4 is the floor: Core Audio process taps gained the user-consent / TCC layer
// (NSAudioCaptureUsageDescription) there. The Info.plist is embedded into the bare
// executable's __TEXT,__info_plist section via the linker flags below so TCC can read the
// usage-description strings (a bare SPM executable has no app bundle).
let package = Package(
    name: "vmixer",
    platforms: [.macOS("14.4")],
    targets: [
        // Plain-C support: the lock-free SPSC ring buffer used on the real-time audio path.
        // Kept in C so the hot path provably never calls the Swift/ObjC runtime.
        .target(name: "CMixerSupport"),
        .executableTarget(
            name: "vmixer",
            dependencies: ["CMixerSupport"],
            path: "Sources/vmixer",
            swiftSettings: [
                // Real-time audio + heavy C interop: keep Swift 5 language mode to avoid
                // strict-concurrency friction on the audio callbacks and global engine state.
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                // Embed Info.plist into the bare executable. Path is resolved relative to
                // the package root (the linker's working directory during `swift build`).
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info.plist",
                ]),
            ]
        )
    ]
)
