import Foundation

/// The configuration already decided, which does not change anymore: the process environment wins over the code,
/// and the code, over the default. This is where the SDK refuses to turn on.
struct Config: Sendable {
    /// Why the SDK does not turn on.
    enum Refusal: Error, Equatable {
        case disabled
        case key(String)
        case secretKey
        case host
    }

    let key: Key
    let host: String
    let env: String
    let service: String
    let release: String?
    let logLevel: FitaLogLevel
    let redact: Redact
    let beforeSend: (@Sendable (FitaItem) -> FitaItem?)?
    let targets: Targets
    let ignored: IgnoredErrors
    let burst: FitaBurst
    let batch: FitaBatch
    /// The user's properties Fita keeps; the others only decide flags.
    let keepProperties: [String]
    let directory: URL
    /// The device traces may be turned on in Fita.
    let traces: Bool
    /// The `FitaBridge` mode: Analytics and the flags belong to the outer SDK.
    let hybrid: Bool

    /// In `development`, the SDK writes to the console what it would send, and does not send it.
    var dryRun: Bool { env == "development" }

    /// `warn` hears each value that does not hold, with the topic: the SDK uses the default in its place.
    static func resolve(
        key rawKey: String?, options o: FitaOptions, environment: [String: String], device: Device,
        warn: (_ topic: String, _ message: String) -> Void = { _, _ in }
    ) -> Result<Config, Refusal> {
        func fromEnv(_ name: String) -> String? {
            guard let value = environment[name]?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
            return value
        }
        if let enabled = fromEnv("FITA_ENABLED")?.lowercased() {
            if ["0", "false", "no", "off"].contains(enabled) { return .failure(.disabled) }
        } else if !o.enabled {
            return .failure(.disabled)
        }
        let key: Key
        switch Key.parse(fromEnv("FITA_KEY") ?? rawKey) {
        case .failure(let error): return .failure(.key(error.text))
        case .success(let parsed): key = parsed
        }
        // it gives access to the project's data, and the app goes to anyone's device
        if key.kind == .secret { return .failure(.secretKey) }
        guard let host = (fromEnv("FITA_HOST") ?? o.host).map(Key.safeHost) ?? Key.regionHost(key.region) else {
            return .failure(.host)
        }
        let env = fromEnv("FITA_ENV") ?? o.env ?? "production"
        let named = fromEnv("FITA_LOG_LEVEL")
        let level = named.flatMap(FitaLogLevel.init(name:)) ?? o.logLevel
        if let named, FitaLogLevel(name: named) == nil {
            warn("start:logLevel", "FITA_LOG_LEVEL \"\(named)\" is not a level: use debug, info, warn or error.")
        }
        if !o.burst.isValid {
            warn(
                "start:burst",
                "burst takes a max from zero and a period from 0.001 s: using \(FitaBurst().max) per \(FitaBurst().period) s.")
        }
        if o.captureHangs, !(o.hangThreshold > 0) {
            warn("start:hangThreshold", "hangThreshold must be more than zero: using \(HangWatchdog.defaultThreshold) s.")
        }
        let config = Config(
            key: key, host: host, env: env,
            service: fromEnv("FITA_SERVICE") ?? o.service ?? device.appIdentifier ?? "ios",
            release: fromEnv("FITA_RELEASE") ?? o.release ?? device.release,
            logLevel: level ?? (env == "production" ? .info : .debug),
            redact: Redact(o.redact), beforeSend: o.beforeSend,
            targets: Targets(o.tracePropagationTargets, o.tracePropagationExpressions),
            ignored: IgnoredErrors(o.ignoreErrors, o.ignoreErrorExpressions),
            burst: o.burst.isValid ? o.burst : FitaBurst(), batch: o.batch.checked { warn("start:\($0)", $1) },
            keepProperties: o.keepProperties,
            directory: o.directory ?? Device.defaultDirectory(),
            // the outer SDK has its own, and in development nothing is sent
            traces: o.traces && !o.hybrid && env != "development", hybrid: o.hybrid
        )
        config.explain(warn)
        return .success(config)
    }

    /// Says what in the configuration is probably not what the app meant.
    private func explain(_ warn: (_ topic: String, _ message: String) -> Void) {
        if !redact.released.isEmpty {
            warn(
                "redact:allow", "redact.allow lets \(redact.released.joined(separator: ", ")) through: the value goes to Fita in the clear."
            )
        }
        let options = [
            ("redact.expressions", redact.expressions), ("ignoreErrorExpressions", ignored.expressions),
            ("tracePropagationExpressions", targets.expressions),
        ]
        for (option, expressions) in options {
            for source in expressions.invalid {
                warn("\(option):\(source)", "the expression \"\(source)\" in \(option) does not compile and was left out.")
            }
        }
        if release == nil, !dryRun {
            warn("start:release", "no release: set options.release to the app's version, so Fita can tell which one an error started in.")
        }
    }

    // MARK: - The requests

    /// A JSON request, with the key in the header.
    func post(_ path: String, _ body: String) -> Outgoing {
        outgoing(path, body, ["Authorization": "Bearer \(key.value)", "Content-Type": "application/json"])
    }

    /// A chunk of the session recording: JSON, compressed where the system can.
    func recording(_ body: String) -> Outgoing {
        var request = post("/v1/replay", body)
        if let packed = Gzip.pack(request.body) {
            request.body = packed
            request.headers["Content-Encoding"] = "gzip"
        }
        return request
    }

    /// A question, with the key in the address.
    func get(_ path: String) -> Outgoing {
        var request = outgoing(path, "", [:])
        request.method = "GET"
        return request
    }

    /// An error, in Sentry's envelope, which carries the key in its own header.
    func envelope(_ body: String) -> Outgoing {
        outgoing(
            "/api/1/envelope/", body,
            [
                "Content-Type": "application/x-sentry-envelope",
                "X-Sentry-Auth": "Sentry sentry_version=7, sentry_key=\(key.value), sentry_client=\(Client.userAgent)",
            ])
    }

    private func outgoing(_ path: String, _ body: String, _ headers: [String: String]) -> Outgoing {
        var headers = headers
        headers["User-Agent"] = Client.userAgent
        // the `!` does not fail: `Key.safeHost` only returns an address that `URL` reads
        // swift-format-ignore: NeverForceUnwrap
        return Outgoing(url: URL(string: host + path)!, headers: headers, body: Data(body.utf8))
    }
}
