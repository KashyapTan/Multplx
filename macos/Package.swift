// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Multplx",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.5")
    ],
    targets: [
        .executableTarget(name: "Multplx", dependencies: ["SwiftTerm"], resources: [
            .copy("Resources/multplx-orbit.svg"),
            .copy("Resources/multplx-orbit-white.svg"),
            .copy("Resources/NativeKit"),
            .copy("Resources/Reservoir")
        ]),
        .testTarget(name: "MultplxTests", dependencies: ["Multplx"])
    ]
)
