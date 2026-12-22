// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Cardamom",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "CardamomCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "Cardamom", dependencies: ["CardamomCore"]),
        .executableTarget(name: "cardamom-cli", dependencies: ["CardamomCore"]),
        .testTarget(name: "CardamomCoreTests", dependencies: ["CardamomCore"]),
    ]
)
