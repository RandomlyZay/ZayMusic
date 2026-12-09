// swift-tools-version:5.10
// Runs the app's Foundation-only logic and its tests on Linux. The app itself builds from
// project.yml or scripts/native-ios-linux.py.
import PackageDescription

let package = Package(
    name: "ZayMusic",
    targets: [
        .target(name: "ZayMusic", path: "ZayMusic/Logic"),
        .testTarget(name: "ZayMusicTests", dependencies: ["ZayMusic"], path: "ZayMusicTests/Logic"),
    ]
)
