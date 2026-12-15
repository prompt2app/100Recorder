// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Recorder",
    platforms: [.macOS(.v15)],
    targets: [
        .systemLibrary(name: "CLame", path: "Sources/CLame"),
        .executableTarget(
            name: "Recorder",
            dependencies: ["CLame"],
            path: "Sources/Recorder",
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
