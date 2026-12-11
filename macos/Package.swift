// swift-tools-version: 5.9
import PackageDescription

// ModelMonitorCore holds everything that can be tested without a screen; the
// executable adds the status item, the menu, and the bridge process.
let package = Package(
    name: "ModelMonitor",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "ModelMonitorCore", path: "Sources/ModelMonitorCore"),
        .executableTarget(name: "ModelMonitor", dependencies: ["ModelMonitorCore"], path: "Sources/ModelMonitor"),
        .testTarget(name: "ModelMonitorCoreTests", dependencies: ["ModelMonitorCore"], path: "Tests/ModelMonitorCoreTests"),
        .testTarget(name: "ModelMonitorTests", dependencies: ["ModelMonitor", "ModelMonitorCore"], path: "Tests/ModelMonitorTests"),
    ]
)
