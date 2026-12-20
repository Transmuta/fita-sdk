import Darwin
import Fita
import Flutter
import Foundation
import UIKit

/// The iOS part of fita_sh. Dart asks here for what only iOS knows (the app's folder, the version, the device, when
/// the process started) and turns on Fita's iOS SDK only for crashes and app hangs (`FitaBridge`). No call here
/// returns an error to Dart.
public final class FitaShPlugin: NSObject, FlutterPlugin {
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "sh.fita/flutter", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(FitaShPlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "info":
            result(Self.info())
        case "start":
            Self.start(args)
            result(nil)
        case "scope":
            FitaBridge.scope(
                userId: Self.text(args["userId"]),
                flags: args["flags"] as? [String: String] ?? [:],
                screen: Self.text(args["screen"])
            )
            result(nil)
        case "close":
            // close waits for the send: off the main thread, and the answer comes back on it
            let timeout = ((args["timeoutMs"] as? NSNumber)?.doubleValue ?? 2000) / 1000
            let reply = Reply(result)
            Task.detached {
                let ok = await Fita.close(timeout: timeout)
                DispatchQueue.main.async { reply.send(ok) }
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private static func text(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty else { return nil }
        return s
    }

    private static func start(_ args: [String: Any]) {
        var o = FitaOptions()
        o.host = text(args["host"])
        o.env = text(args["env"])
        o.release = text(args["release"])
        o.service = text(args["service"])
        o.captureCrashes = (args["crashes"] as? Bool) ?? true
        o.captureHangs = (args["hangs"] as? Bool) ?? true
        FitaBridge.start(key: text(args["key"]), options: o)
    }

    private static func info() -> [String: Any] {
        var m: [String: Any] = ["os": "iOS", "family": "iOS", "manufacturer": "Apple", "brand": "Apple"]
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            m["dir"] = caches.appendingPathComponent("sh.fita.flutter", isDirectory: true).path
        }
        m["osVersion"] = UIDevice.current.systemVersion
        if let model = machine() { m["model"] = model }
        #if arch(arm64)
        m["arch"] = "arm64"
        #elseif arch(x86_64)
        m["arch"] = "x86_64"
        #endif
        let bundle = Bundle.main
        if let id = bundle.bundleIdentifier { m["appId"] = id }
        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { m["appVersion"] = version }
        if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String { m["appBuild"] = build }
        if let start = processStart() { m["processStart"] = start }
        return m
    }

    // the device's model (iPhone17,1), not the name the user gave it
    private static func machine() -> String? {
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        // the field is a fixed array of C characters: a copy, so as not to read `info` while it is being pointed to
        let machine = info.machine
        let capacity = MemoryLayout.size(ofValue: machine)
        return withUnsafeBytes(of: machine) { raw in
            String(decoding: raw.prefix(capacity).prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // when the process started, in ms since 1970, for the startup time
    private static func processStart() -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var proc = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &proc, &size, nil, 0) == 0 else { return nil }
        let start = proc.kp_proc.p_un.__p_starttime
        return Int64(start.tv_sec) * 1000 + Int64(start.tv_usec) / 1000
    }
}

/// The answer to Dart, carried from one thread to another.
private final class Reply: @unchecked Sendable {
    private let result: FlutterResult

    init(_ result: @escaping FlutterResult) {
        self.result = result
    }

    func send(_ value: Any?) {
        result(value)
    }
}
