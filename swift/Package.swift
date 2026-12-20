// swift-tools-version:6.2
// The Fita SDK for iOS: a single product, `Fita`, with no dependency at all. The swift-log handler lives in a
// separate package (`fita-swift-log/`), so that an app that does not use swift-log does not have to download it.
import PackageDescription

let package = Package(
    name: "Fita",
    // iOS 15 is the minimum Xcode 27 accepts (the same floor as Sentry Cocoa); the promised support is for the
    // last two major versions of iOS. macOS is here so that the tests run on a Mac without a simulator.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "Fita", targets: ["Fita"])
    ],
    targets: [
        // what has to run inside a signal, and what only Apple exposes in C
        .target(name: "FitaCrash"),
        .target(name: "Fita", dependencies: ["FitaCrash"]),
        .testTarget(name: "FitaTests", dependencies: ["Fita"]),
    ],
    swiftLanguageModes: [.v6]
)
