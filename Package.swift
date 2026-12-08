// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UsageMonitor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "UsageMonitorCore", targets: ["UsageMonitorCore"]),
        .executable(name: "UsageMonitor", targets: ["UsageMonitor"])
    ],
    targets: [
        .target(
            name: "UsageMonitorCore",
            path: "Sources/UsageMonitorCore"
        ),
        .executableTarget(
            name: "UsageMonitor",
            dependencies: ["UsageMonitorCore"],
            path: "Sources/UsageMonitor"
        ),
        .testTarget(
            name: "UsageMonitorCoreTests",
            dependencies: ["UsageMonitorCore"],
            path: "Tests/UsageMonitorCoreTests"
        )
    ]
)
