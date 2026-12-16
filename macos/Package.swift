// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Multplx",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.5")
    ],
    targets: [
        .target(name: "ScrollChrome", swiftSettings: [
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .target(name: "PersonalShell", dependencies: ["SwiftTerm", "ScrollChrome"], swiftSettings: [
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .target(name: "PowerLease", swiftSettings: [
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .testTarget(name: "PowerLeaseTests", dependencies: ["PowerLease"]),
        .target(name: "HostBridge"),
        .executableTarget(name: "MultplxService", dependencies: ["HostBridge"]),
        .testTarget(name: "HostBridgeTests", dependencies: ["HostBridge"]),
        .executableTarget(name: "Multplx", dependencies: ["PersonalShell", "HostBridge", "PowerLease", "ScrollChrome"], resources: [
            .copy("Resources/multplx-orbit.svg"),
            .copy("Resources/multplx-orbit-white.svg"),
            .copy("Resources/NativeKit"),
            .copy("Resources/Reservoir")
        ], swiftSettings: [
            // Check app code in the existing test build, independently of dependency warnings.
            .unsafeFlags(["-strict-concurrency=complete", "-warnings-as-errors"], .when(configuration: .debug))
        ]),
        .target(name: "TestRunLoop", path: "Tests/TestRunLoop", publicHeadersPath: "."),
        .testTarget(name: "MultplxTests", dependencies: ["Multplx", "PersonalShell", "HostBridge", "TestRunLoop", "ScrollChrome"])
    ]
)
