// swift-tools-version: 5.9
// The iOS part of fita_sh: Fita's iOS SDK (the `Fita` product, without dependencies), turned on only for crashes
// (signals and Objective-C exceptions) and app hangs (FitaBridge). The rest (sending, queue, flags, redaction) is
// Dart.
import PackageDescription

let local = Context.environment["FITA_SWIFT_LOCAL"] != nil

let package = Package(
    name: "fita_sh",
    platforms: [
        // the minimum of Fita's iOS SDK (and of Sentry Cocoa)
        .iOS("15.0")
    ],
    products: [
        .library(name: "fita-sh", targets: ["fita_sh"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        // Whoever installs from pub.dev downloads the iOS SDK from the mirror. In the fita-sdk repository,
        // `FITA_SWIFT_LOCAL=1` uses the one in the swift/ folder.
        local
            ? .package(name: "Fita", path: "../../../../swift")
            : .package(url: "https://github.com/Transmuta/fita-swift.git", from: "0.2.0"),
    ],
    targets: [
        // Objective-C, only for the app's start: Swift has nothing that runs before main
        .target(name: "fita_sh_starts"),
        .target(
            name: "fita_sh",
            dependencies: [
                "fita_sh_starts",
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "Fita", package: local ? "Fita" : "fita-swift"),
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
