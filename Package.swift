// swift-tools-version:5.9
//
// Reos SDK for iOS. This directory is the package root on purpose: public
// Swift Package Manager distribution needs Package.swift at the root of a
// repository, so `sdk/ios/` is mirrored as-is into that repository and
// nothing here may reach outside it.
//
// System frameworks only, for a minimal binary.
import PackageDescription

let package = Package(
    name: "ReosSDK",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ReosSDK", targets: ["ReosSDK"]),
    ],
    targets: [
        .target(
            name: "ReosSDK",
            path: "Sources/ReosSDK",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "ReosSDKTests",
            dependencies: ["ReosSDK"],
            path: "Tests/ReosSDKTests",
            // Golden bytes the server's tests read too.
            resources: [.copy("Fixtures")]
        ),
    ]
)
