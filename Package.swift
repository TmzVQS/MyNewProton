// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyNewProton",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Fetched and adapted by fetch-sdk.sh (not committed).
        .package(path: "Vendor/sdk-swift"),
    ],
    targets: [
        // Declarations of the OpenPGP functions shipped inside the SDK's static library.
        .target(name: "CProtonCrypto", path: "Sources/CProtonCrypto"),
        .executableTarget(
            name: "MyNewProton",
            dependencies: [
                "CProtonCrypto",
                .product(name: "ProtonDriveSDK", package: "sdk-swift"),
            ],
            path: "Sources/MyNewProton",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The Finder extension (File Provider). Core/ and Drive/ are symbolic links to the
        // app's folders: the same code, compiled a second time for the extension.
        .executableTarget(
            name: "MyNewProtonFinder",
            dependencies: [
                "CProtonCrypto",
                .product(name: "ProtonDriveSDK", package: "sdk-swift"),
            ],
            path: "Sources/MyNewProtonFinder",
            swiftSettings: [.swiftLanguageMode(.v5), .define("FINDER_EXTENSION")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]
        ),
    ]
)
