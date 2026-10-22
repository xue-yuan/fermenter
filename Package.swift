// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fermenter",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Fermenter", targets: ["Fermenter"])
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "Fermenter",
            dependencies: [],
            path: "Sources/Fermenter"
        ),
        .testTarget(
            name: "FermenterTests",
            dependencies: ["Fermenter"],
            path: "Tests/FermenterTests"
        ),
    ]
)
