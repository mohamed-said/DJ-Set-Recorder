// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SetRecorder",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CRealtime"),
        .target(name: "RecorderCore", dependencies: ["CRealtime"]),
        .executableTarget(name: "SetRecorder", dependencies: ["RecorderCore"]),
        .executableTarget(name: "coretests", dependencies: ["RecorderCore", "CRealtime"]),
    ]
)
