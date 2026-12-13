// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MurmApp",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "Murm", targets: ["MurmApp"]),
    ],
    targets: [
        .executableTarget(
            name: "MurmApp",
            path: "Sources/MurmApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreAudio"),
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
