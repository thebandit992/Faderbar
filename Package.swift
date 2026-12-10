// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Faderbar",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Faderbar",
            path: "Sources/Faderbar"
        ),
        .testTarget(
            name: "FaderbarTests",
            dependencies: ["Faderbar"],
            path: "Tests/FaderbarTests"
        ),
    ]
)
