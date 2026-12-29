// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Multplx",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ScrollChrome", swiftSettings: [
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .target(name: "PowerLease", swiftSettings: [
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .testTarget(name: "PowerLeaseTests", dependencies: ["PowerLease"]),
        .target(name: "HostBridge"),
        .executableTarget(name: "MultplxService", dependencies: ["HostBridge"]),
        .testTarget(name: "HostBridgeTests", dependencies: ["HostBridge"]),
        .executableTarget(name: "Multplx", dependencies: ["HostBridge", "PowerLease", "ScrollChrome"], resources: [
            .copy("Resources/Multplx-Horizontal-White.svg"),
            .copy("Resources/Multplx-White.svg"),
            .copy("Resources/WidgetShell.js"),
            .copy("Resources/WidgetSDK.js"),
            .copy("Resources/Fonts"),
            .copy("Resources/NativeKit"),
            .copy("Resources/Reservoir")
        ], swiftSettings: [
            // Check the app code in the existing test build.
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .target(name: "TestRunLoop", path: "Tests/TestRunLoop", publicHeadersPath: "."),
        .testTarget(name: "MultplxTests", dependencies: ["Multplx", "HostBridge", "TestRunLoop", "ScrollChrome"])
    ]
)
