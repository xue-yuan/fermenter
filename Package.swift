// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fermenter",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Fermenter", targets: ["Fermenter"])
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "Fermenter",
            dependencies: [],
            path: "Sources/Fermenter",
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        )
    ]
)
