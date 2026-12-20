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
    let targets: [String]
    let directory: URL
    /// The `FitaBridge` mode: Analytics and the flags belong to the outer SDK.
    let hybrid: Bool

    /// In `development`, the SDK writes to the console what it would send, and does not send it.
    var dryRun: Bool { env == "development" }

    static func resolve(
        key rawKey: String?, options o: FitaOptions, environment: [String: String], device: Device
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
        let level = fromEnv("FITA_LOG_LEVEL").flatMap(FitaLogLevel.init(name:)) ?? o.logLevel
        return .success(
            Config(
                key: key, host: host, env: env,
                service: fromEnv("FITA_SERVICE") ?? o.service ?? device.appIdentifier ?? "ios",
                release: fromEnv("FITA_RELEASE") ?? o.release ?? device.release,
                logLevel: level ?? (env == "production" ? .info : .debug),
                redact: Redact(o.redact), beforeSend: o.beforeSend, targets: o.tracePropagationTargets,
                directory: o.directory ?? Device.defaultDirectory(), hybrid: o.hybrid
            ))
    }

    // MARK: - The requests

    /// A JSON request, with the key in the header.
    func post(_ path: String, _ body: String) -> Outgoing {
        outgoing(path, body, ["Authorization": "Bearer \(key.value)", "Content-Type": "application/json"])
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
