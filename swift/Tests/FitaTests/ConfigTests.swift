import Foundation
import XCTest

@testable import Fita

final class ConfigTests: XCTestCase {
    private let device = Device(
        osName: "iOS", osVersion: "26.1.0", model: "iPhone17,1", appVersion: "1.4.2", appBuild: "87", appIdentifier: "com.shop.app"
    )

    private func resolve(
        _ key: String? = publicKey, environment: [String: String] = [:], change: (inout FitaOptions) -> Void = { _ in }
    ) throws -> Config {
        var o = FitaOptions()
        change(&o)
        return try Config.resolve(key: key, options: o, environment: environment, device: device).get()
    }

    func testDefaultsComeFromTheAppAndTheKey() throws {
        let config = try resolve()
        XCTAssertEqual(config.host, "https://in-br.fita.sh")
        XCTAssertEqual(config.env, "production")
        XCTAssertEqual(config.service, "com.shop.app")
        XCTAssertEqual(config.release, "1.4.2+87")
        XCTAssertEqual(config.logLevel, .info)
        XCTAssertFalse(config.dryRun)
        XCTAssertEqual(config.directory.lastPathComponent, "sh.fita")
        XCTAssertEqual(try resolve { $0.env = "staging" }.logLevel, .debug, "outside production, debug goes out")
        XCTAssertTrue(try resolve { $0.env = "development" }.dryRun)
    }

    func testEveryVariableWinsOverTheCode() throws {
        let environment = [
            "FITA_SERVICE": "from-environment", "FITA_ENV": " staging ", "FITA_RELEASE": "9.9.9", "FITA_LOG_LEVEL": "Warning",
            "FITA_HOST": "https://collector.example/", "FITA_KEY": publicKey,
        ]
        let config = try resolve("another", environment: environment) { o in
            o.service = "from-code"
            o.env = "production"
            o.release = "1.0.0"
            o.logLevel = .debug
            o.host = "https://another.example"
        }
        XCTAssertEqual(config.service, "from-environment")
        XCTAssertEqual(config.env, "staging")
        XCTAssertEqual(config.release, "9.9.9")
        XCTAssertEqual(config.logLevel, .warn)
        XCTAssertEqual(config.host, "https://collector.example")
        XCTAssertEqual(config.key.value, publicKey)
        // empty or meaningless, it is as if it were not there
        let empty = try resolve(environment: ["FITA_SERVICE": "  ", "FITA_LOG_LEVEL": "shout"]) { $0.logLevel = .error }
        XCTAssertEqual(empty.service, "com.shop.app")
        XCTAssertEqual(empty.logLevel, .error)
    }

    func testWhyItDoesNotStart() {
        func refusal(_ key: String?, _ environment: [String: String] = [:], _ change: (inout FitaOptions) -> Void = { _ in }) -> Config
            .Refusal?
        {
            do {
                _ = try resolve(key, environment: environment, change: change)
                return nil
            } catch { return error as? Config.Refusal }
        }
        XCTAssertEqual(refusal(nil), .key("no key"))
        XCTAssertEqual(refusal("  "), .key("no key"))
        XCTAssertEqual(refusal(secretKey), .secretKey)
        XCTAssertEqual(refusal(publicKey, [:]) { $0.host = "http://collector.example" }, .host)
        XCTAssertEqual(refusal(publicKey, [:]) { $0.enabled = false }, .disabled)
        for off in ["0", "false", "NO", "off"] { XCTAssertEqual(refusal(publicKey, ["FITA_ENABLED": off]), .disabled, off) }
        XCTAssertNil(refusal(publicKey, ["FITA_ENABLED": "1"]) { $0.enabled = false }, "the variable wins over the code")
    }

    func testLevelNamesFromTheEnvironment() {
        let names: [(String, FitaLogLevel?)] = [
            ("TRACE", .debug), ("debug", .debug), ("info", .info), ("notice", .info), ("warn", .warn), ("warning", .warn),
            ("error", .error), ("critical", .error), ("fatal", .error), ("", nil),
        ]
        for (name, level) in names { XCTAssertEqual(FitaLogLevel(name: name), level, name) }
        XCTAssertEqual([FitaLogLevel.debug, .info, .warn, .error].map(\.name), ["debug", "info", "warn", "error"])
    }

    func testTheDeviceInTheErrorContext() {
        let contexts = device.contexts
        XCTAssertEqual(contexts["os"]?["version"]?.string, "26.1.0")
        XCTAssertEqual(contexts["device"]?["model"]?.string, "iPhone17,1")
        XCTAssertEqual(contexts["device"]?["family"]?.string, "iPhone")
        XCTAssertEqual(contexts["app"]?["app_build"]?.string, "87")
        XCTAssertEqual(contexts["app"]?["app_identifier"]?.string, "com.shop.app")
        func release(_ version: String?, _ build: String?) -> String? {
            Device(osName: "iOS", osVersion: "", model: "x86_64", appVersion: version, appBuild: build, appIdentifier: nil).release
        }
        XCTAssertEqual(release("88", "88"), "88", "an equal version and build go out only once, as in symbols.sh")
        XCTAssertEqual(release("1.0", nil), "1.0")
        XCTAssertNil(release(nil, "88"))
    }

    /// What the outer SDK (Flutter, React Native) turns on here: only crashes, even if the options ask for more.
    func testTheBridgeTurnsOnOnlyTheCrashes() {
        var o = FitaOptions()
        o.env = "staging"
        o.captureHangs = false
        let bridged = FitaBridge.onlyCrashes(o)
        XCTAssertTrue(bridged.hybrid)
        XCTAssertFalse(bridged.screens)
        XCTAssertFalse(bridged.appOpen)
        XCTAssertEqual(bridged.consent, .pending)
        XCTAssertTrue(bridged.captureCrashes)
        XCTAssertFalse(bridged.captureHangs)
        XCTAssertEqual(bridged.env, "staging")
    }
}

final class GuardTests: XCTestCase {
    func testTheSameWarningOncePerMinute() {
        let console = Console()
        let clock = Clock()
        let guardian = Guard(console: console.sink, now: clock.now)
        guardian.warn("a", "one")
        guardian.warn("a", "two")
        guardian.warn("b", "another topic")
        clock.advance(61)
        guardian.warn("a", "three")
        XCTAssertEqual(console.all, ["[fita] one", "[fita] another topic", "[fita] three"])
    }

    /// A `beforeSend` that writes a log would enter itself forever.
    func testWhatTheAppCallsFromInsideDoesNotComeBack() async {
        let transport = FakeTransport()
        transport.flags = ["a": ("on", "")]
        let box = Locked<Client?>(nil)
        let answers = Locked<[Bool]>([])
        let client = makeClient(transport: transport)
        client.start(
            key: publicKey,
            options: options(temporaryFolder()) { o in
                o.beforeSend = { item in
                    guard item.kind == .log, let client = box.withLock({ $0 }) else { return item }
                    client.log(.info, "from inside", nil)
                    let flag = client.flag("a", fallback: false)
                    answers.withLock { $0.append(flag) }
                    return item
                }
            })
        box.withLock { $0 = client }
        _ = await client.ready(timeout: 60)
        client.log(.info, "from outside", nil)
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(transport.to("/v1/logs").flatMap(\.items).compactMap { $0["message"]?.string }, ["from outside"])
        XCTAssertEqual(answers.withLock { $0 }, [false], "from inside, the flag answers with the fallback")
        _ = await client.close(timeout: 1)
    }

    func testTheOptionsThatDoNotHoldAreSaid() {
        let console = Console()
        let client = makeClient(console: console)
        client.start(
            key: publicKey,
            options: options(temporaryFolder()) { o in
                o.redact.allow = ["token", "cpf"]
                o.redact.expressions = ["(", "^internal"]
            })
        client.start(key: publicKey, options: options(temporaryFolder()))
        XCTAssertEqual(console.all.count, 3, "\(console.all)")
        XCTAssertTrue(console.all[0].contains("redact.allow lets token through"), console.all[0])
        XCTAssertTrue(console.all[1].contains("the expression \"(\" in redact.expressions"), console.all[1])
        XCTAssertTrue(console.all[2].contains("the first configuration stays"))
    }
}
