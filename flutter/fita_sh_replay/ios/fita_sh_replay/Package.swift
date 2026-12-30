// swift-tools-version: 5.9
// The iOS part of fita_sh_replay: it draws the blocks that Dart read, and makes the file of the picture. The queue, the
// sending and the visit are fita_sh's, in Dart, as on Android: nothing of Fita's iOS SDK is needed here.
import PackageDescription

let package = Package(
    name: "fita_sh_replay",
    platforms: [
        // the same as fita_sh
        .iOS("15.0")
    ],
    products: [
        .library(name: "fita-sh-replay", targets: ["fita_sh_replay"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "fita_sh_replay",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
