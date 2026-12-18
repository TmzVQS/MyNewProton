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
    ]
)
