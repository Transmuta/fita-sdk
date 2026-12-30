import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The device and the app, for the `contexts` of the errors: the system, the model and the app's version. Nothing
/// that identifies the user (neither the device's name nor an advertising identifier).
struct Device: Sendable {
    let osName: String
    let osVersion: String
    let model: String
    let appVersion: String?
    let appBuild: String?
    let appIdentifier: String?

    static func current() -> Device {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let info = Bundle.main.infoDictionary ?? [:]
        return Device(
            osName: osName,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            model: model(),
            appVersion: info["CFBundleShortVersionString"] as? String,
            appBuild: info["CFBundleVersion"] as? String,
            appIdentifier: Bundle.main.bundleIdentifier
        )
    }

    private static var osName: String {
        #if os(iOS)
        return "iOS"
        #elseif os(macOS)
        return "macOS"
        #elseif os(tvOS)
        return "tvOS"
        #elseif os(visionOS)
        return "visionOS"
        #elseif os(watchOS)
        return "watchOS"
        #elseif os(Linux)
        return "Linux"
        #else
        return "unknown"
        #endif
    }

    /// The model (`iPhone16,2`); on the simulator, the one of the simulated device.
    private static func model() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        #if canImport(Darwin)
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
        var name = utsname()
        uname(&name)
        return withUnsafeBytes(of: name.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #endif
    }

    /// The app's version as the default release: `1.4.2+87`.
    var release: String? {
        guard let appVersion else { return nil }
        if let appBuild, appBuild != appVersion { return "\(appVersion)+\(appBuild)" }
        return appVersion
    }

    private var family: String {
        for prefix in ["iPhone", "iPad", "iPod", "AppleTV", "Watch", "Mac"] where model.hasPrefix(prefix) { return prefix }
        return osName
    }

    /// The system, as the device traces say it: an iPad has a name of its own there.
    var tracesName: String { osName == "iOS" && model.hasPrefix("iPad") ? "iPadOS" : osName }

    var contexts: JSON {
        var app: [(String, JSON)] = []
        if let appVersion { app.append(("app_version", .string(appVersion))) }
        if let appBuild { app.append(("app_build", .string(appBuild))) }
        if let appIdentifier { app.append(("app_identifier", .string(appIdentifier))) }
        return .object([
            ("os", .object([("name", .string(osName)), ("version", .string(osVersion))])),
            ("device", .object([("model", .string(model)), ("family", .string(family))])),
            ("app", .object(app)),
        ])
    }

    /// The SDK's folder: `Library/Caches/sh.fita`, which does not go to the device's backup.
    static func defaultDirectory() -> URL {
        let caches =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("sh.fita", isDirectory: true)
    }
}
