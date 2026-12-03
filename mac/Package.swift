// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Spark",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "Spark",
            path: "Sources/Spark",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
