// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MatchTrackerKit",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .watchOS(.v10),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MatchTrackerKit",
            targets: ["MatchTrackerKit"]
        )
    ],
    targets: [
        .target(
            name: "MatchTrackerKit",
            resources: [.process("Localizable.xcstrings")]
        ),
        .testTarget(
            name: "MatchTrackerKitTests",
            dependencies: ["MatchTrackerKit"],
            exclude: ["Fixtures"]
        )
    ]
)
