// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ACCUsageMonitor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ACCUsageMonitorCore", targets: ["ACCUsageMonitorCore"]),
        .executable(name: "ACCUsageMonitor", targets: ["ACCUsageMonitor"])
    ],
    targets: [
        .target(
            name: "ACCUsageMonitorCore",
            path: "Sources/ACCUsageMonitorCore"
        ),
        .executableTarget(
            name: "ACCUsageMonitor",
            dependencies: ["ACCUsageMonitorCore"],
            path: "Sources/ACCUsageMonitor"
        ),
        .testTarget(
            name: "ACCUsageMonitorCoreTests",
            dependencies: ["ACCUsageMonitorCore"],
            path: "Tests/ACCUsageMonitorCoreTests"
        )
    ]
)
