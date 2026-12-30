// The iOS side of the end-to-end test app (e2e/flutter-ios.sh), what MainActivity is on Android. The step, the key,
// the host and the run come in the environment (simctl passes SIMCTL_CHILD_FITA_E2E_*) and go to Dart's main. Dart
// returns the result through the `scenario` channel, and it goes to the console, where the script reads it.
// "files" says what the SDKs kept in the app's folder (the Dart error, in Caches/sh.fita.flutter/errors, and the
// one from the iOS part, in Caches/sh.fita/crash), now and at launch, before the SDKs turn on. "span" writes the name
// of a device trace to the console. "folder" is where the recording's pictures go, for flutter/scripts/replay-ios.sh to
// fetch, and the view "secret" is one of UIKit's with a text in it. "crashNative" raises an NSException on the main thread, unhandled.
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private let engine = FlutterEngine(name: "scenario")
    private var atOpen: [String: String] = [:]

    override func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // what was kept from the previous time, before Flutter (and the SDKs) start
        atOpen = Self.saved()
        let environment = ProcessInfo.processInfo.environment
        let args = ["step", "key", "host", "release"].map { "\($0)=\(environment["FITA_E2E_\($0.uppercased())"] ?? "")" }
        engine.run(withEntrypoint: nil, libraryURI: nil, initialRoute: nil, entrypointArgs: args)
        // only after `run`: the engine refuses a handler before it; Dart only calls once the step is over
        let channel = FlutterMethodChannel(name: "scenario", binaryMessenger: engine.binaryMessenger)
        channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
        GeneratedPluginRegistrant.register(with: engine)
        engine.registrar(forPlugin: "Secret")?.register(SecretFactory(), withId: "secret")
        let window = UIWindow(frame: UIScreen.main.bounds)
        if environment["FITA_E2E_NATIVE"] == "1" {
            // an app with a native screen first, and Flutter 3 s later
            let native = UIViewController()
            let label = UILabel(frame: window.bounds)
            label.text = "native screen"
            native.view.addSubview(label)
            window.rootViewController = native
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [engine] in
                window.rootViewController = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
            }
        } else {
            window.rootViewController = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
        }
        window.makeKeyAndVisible()
        self.window = window
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "result":
            let lines = (arguments["lines"] as? String ?? "").split(separator: "\n")
            for line in lines { print("FITA_E2E \(line)") }
            print("FITA_E2E_END \(arguments["ok"] as? Bool == true ? "ok" : "failed")")
            fflush(stdout)
            result(nil)
        case "span":
            print("FITA_SPAN \(call.arguments as? String ?? "")")
            fflush(stdout)
            result(nil)
        case "folder":
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("replay")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            result(folder.path)
        case "files":
            var files: [String: Any] = Self.saved()
            files["atOpen"] = atOpen
            result(files)
        case "crashNative":
            let message = arguments["message"] as? String ?? ""
            result(nil)
            DispatchQueue.main.async {
                NSException(name: .internalInconsistencyException, reason: message, userInfo: nil).raise()
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private static func saved() -> [String: String] {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return [
            "dart": read(caches.appendingPathComponent("sh.fita.flutter/errors")),
            "native": read(caches.appendingPathComponent("sh.fita/crash")),
        ]
    }

    private static func read(_ folder: URL) -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            (try? Data(contentsOf: folder.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n")
    }
}

/// A view of UIKit's inside Flutter, with the text it is given: the recording has to cover it whole.
private final class SecretFactory: NSObject, FlutterPlatformViewFactory {
    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        SecretView(frame, args as? String ?? "")
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}

private final class SecretView: NSObject, FlutterPlatformView {
    private let label: UILabel

    init(_ frame: CGRect, _ text: String) {
        label = UILabel(frame: frame)
        label.text = text
        label.font = .systemFont(ofSize: 32)
        label.textColor = .black
        label.backgroundColor = .white
    }

    func view() -> UIView { label }
}
