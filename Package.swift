// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "justPhotoExplorer",
    defaultLocalization: "ru",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "justPhotoExplorer", targets: ["PhotoExplorerApp"]),
        .library(name: "PhotoExplorerCore", targets: ["PhotoExplorerCore"]),
        .library(name: "PhotoExplorerLink", targets: ["PhotoExplorerLink"])
    ],
    targets: [
        .target(
            name: "PhotoExplorerCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "PhotoExplorerLink",
            dependencies: ["PhotoExplorerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PhotoExplorerApp",
            dependencies: ["PhotoExplorerCore", "PhotoExplorerLink"],
            resources: [.copy("Assets/artwork.json"), .copy("Assets/designs.json"), .copy("Assets/github.svg")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PhotoExplorerAppTests",
            dependencies: ["PhotoExplorerApp", "PhotoExplorerCore", "PhotoExplorerLink"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PhotoExplorerCoreTests",
            dependencies: ["PhotoExplorerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PhotoExplorerLinkTests",
            dependencies: ["PhotoExplorerLink", "PhotoExplorerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
