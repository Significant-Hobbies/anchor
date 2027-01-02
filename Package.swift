// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Anchor",
    platforms: [
        .macOS("26.0"),
        .iOS("26.0"),
        // watchOS 26 has SwiftData and SwiftUI, but not `SystemLanguageModel` —
        // on-device tagging is compiled out there and the watch relies on the
        // phone/Mac to tag what it captures. See TaggingService.
        .watchOS("26.0"),
    ],
    products: [
        .library(name: "AnchorCore", targets: ["AnchorCore"]),
        .library(name: "AnchorUI", targets: ["AnchorUI"]),
        .executable(name: "anchor-tagging", targets: ["anchor-tagging"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sass-maker/ui-library", exact: "0.1.36"),
        .package(url: "https://github.com/Significant-Hobbies/significanthobbies", revision: "7e5415e21847db92b8598aca0ee22b27757933ab"),
    ],
    targets: [
        .target(
            name: "AnchorCore",
            dependencies: [.product(name: "PersonalSyncKit", package: "significanthobbies", condition: .when(platforms: [.iOS, .macOS, .watchOS]))],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AnchorUI",
            dependencies: [
                "AnchorCore",
                // iOS and macOS only: the watch app keeps AnchorTheme.
                .product(name: "SaaSMakerUI", package: "ui-library", condition: .when(platforms: [.iOS, .macOS])),
                .product(name: "PersonalSyncKit", package: "significanthobbies", condition: .when(platforms: [.iOS, .macOS, .watchOS])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "anchor-tagging",
            dependencies: ["AnchorCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AnchorCoreTests",
            dependencies: ["AnchorCore"],
            resources: [.copy("Fixtures/LegacyNotes.store")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AnchorUITests",
            dependencies: [
                "AnchorUI",
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
