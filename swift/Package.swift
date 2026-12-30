// swift-tools-version:6.2
// The Fita SDK for iOS: `Fita` and, for the app that wants it, the session recording (`FitaReplay`), with no dependency
// at all. An app that does not ask for the recording does not link it. The swift-log handler lives in a separate package
// (`fita-swift-log/`), so that an app that does not use swift-log does not have to download it.
import PackageDescription

let package = Package(
    name: "Fita",
    // iOS 15 is the minimum Xcode 27 accepts (the same floor as Sentry Cocoa); the promised support is for the
    // last two major versions of iOS. macOS is here so that the tests run on a Mac without a simulator.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "Fita", targets: ["Fita"]),
        .library(name: "FitaReplay", targets: ["FitaReplay"]),
    ],
    targets: [
        // what has to run inside a signal, and what only Apple exposes in C
        .target(name: "FitaCrash"),
        .target(name: "Fita", dependencies: ["FitaCrash"]),
        .target(name: "FitaReplay", dependencies: ["Fita"]),
        .testTarget(name: "FitaTests", dependencies: ["Fita"]),
        .testTarget(name: "FitaReplayTests", dependencies: ["Fita", "FitaReplay"]),
    ],
    swiftLanguageModes: [.v6]
)
