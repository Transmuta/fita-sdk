// swift-tools-version:6.2
// The app of the end-to-end test (e2e/README.md, "On mobile"): the same scenario in an executable that runs on
// Linux and on a Mac, with the real core (`FitaE2E`), and in an iOS app for the simulator (`FitaE2EApp`). It uses
// the `Fita` and the `FitaLogging` from these folders and the swift-log locked in Package.resolved. Run it with
// `FITA_SWIFT_LOCAL=1` (e2e/ios.sh already sets it).
import PackageDescription

let package = Package(
    name: "FitaE2E",
    platforms: [.iOS(.v15), .macOS(.v12)],
    dependencies: [
        .package(path: ".."),
        .package(path: "../fita-swift-log"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.17.2"),
    ],
    targets: [
        .target(
            name: "Scenario",
            dependencies: [
                .product(name: "Fita", package: "swift"),
                .product(name: "FitaLogging", package: "fita-swift-log"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .executableTarget(name: "FitaE2E", dependencies: ["Scenario", .product(name: "Fita", package: "swift")]),
        .executableTarget(
            name: "FitaE2EApp",
            dependencies: ["Scenario", .product(name: "Fita", package: "swift"), .product(name: "FitaReplay", package: "swift")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
