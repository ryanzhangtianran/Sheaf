// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PaperLite",
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "Core", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "PaperLite", dependencies: ["Core"], path: "Sources/App"),
        .executableTarget(name: "Check", dependencies: ["Core"]),
    ]
)
