// swift-tools-version:6.2
// The swift-log handler for Fita: `LoggingSystem.bootstrap(Fita.logHandler)`. A package separate from `Fita`,
// because SwiftPM downloads the dependencies of all of a package's products, even the ones the app does not use:
// this way, only those who use swift-log download swift-log.
//
// swift-log belongs to the app: the range goes from the tested minimum to the next major version, and the app is
// the one that picks the version within it. In the fita-sdk repository, `FITA_SWIFT_LOCAL=1` uses the `Fita` from
// the folder above; published (the `fita-swift-log` mirror), the one from the `fita-swift` mirror.
import PackageDescription

let local = Context.environment["FITA_SWIFT_LOCAL"] != nil

let package = Package(
    name: "FitaLogging",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "FitaLogging", targets: ["FitaLogging"])
    ],
    dependencies: [
        local
            ? .package(path: "..")
            : .package(url: "https://github.com/Transmuta/fita-swift.git", "0.1.0"..<"1.0.0"),
        .package(url: "https://github.com/apple/swift-log.git", "1.6.0"..<"2.0.0"),
    ],
    targets: [
        .target(
            name: "FitaLogging",
            dependencies: [
                .product(name: "Fita", package: local ? "swift" : "fita-swift"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .testTarget(name: "FitaLoggingTests", dependencies: ["FitaLogging"]),
    ],
    swiftLanguageModes: [.v6]
)
