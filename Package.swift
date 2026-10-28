// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SimpleRec",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SimpleRec", targets: ["SimpleRec"]),
        .library(name: "SimpleRecCore", targets: ["SimpleRecCore"]),
        .executable(name: "RecordingSmoke", targets: ["RecordingSmoke"])
    ],
    targets: [
        .target(name: "SimpleRecCore"),
        .executableTarget(name: "SimpleRec", dependencies: ["SimpleRecCore"]),
        .executableTarget(name: "RecordingSmoke", dependencies: ["SimpleRecCore"], path: "Tests/RecordingSmoke"),
        .testTarget(name: "SimpleRecCoreTests", dependencies: ["SimpleRecCore"]),
        .testTarget(name: "SimpleRecAppTests", dependencies: ["SimpleRec", "SimpleRecCore"])
    ]
)
