import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The ids of a span created on the device, with its mark: without it, the server's request leaves the request list.
struct SpanIds {
    var trace = Ids.hex(16)
    var span = Ids.deviceMark + Ids.hex(4)

    var traceparent: String { "00-\(trace)-\(span)-01" }
}

/// The spans of a phone app (`contract/device_spans.json`): how the app started, the screen until its first drawing and
/// the request, also the one that never reached the server. Each is a trace of its own.
struct DeviceSpan {
    enum Happened {
        case start(AppStart.Kind)
        case screen(String)
        /// `failure`: why there was no answer, and then `status` is 0.
        case request(method: String, url: String, screen: String?, status: Int, failure: RequestFailure?)
    }

    let name: String
    /// Milliseconds since 1970.
    let start: Double
    let ms: Double
    let isRequest: Bool
    /// A failed request: it goes whatever the draw says.
    let failed: Bool
    let attributes: [(String, JSON)]

    /// What happened, already without what cannot leave the device. `nil`: it is not a span.
    init?(_ what: Happened, start: Double, ms: Double, session: String) {
        // far from any date, or `NaN`: turning it into an integer would take the app down
        guard abs(start) < 1e14, abs(ms) < 1e12 else { return nil }
        self.start = start
        self.ms = max(0, ms)
        var isRequest = false
        var failed = false
        var fields: [(String, JSON)]
        switch what {
        case .start(let kind):
            name = "app.start \(kind.rawValue)"
            fields = [("fita.action", .string("app.start")), ("fita.start", .string(kind.rawValue))]
        case .screen(let screen):
            let page = Screen.template(screen)
            if page.isEmpty { return nil }
            name = "screen \(page)"
            fields = [("fita.action", .string("screen")), ("fita.page", .string(page))]
        case .request(let method, let url, let screen, let status, let why):
            guard let address = Address(url) else { return nil }
            let page = Screen.template(screen)
            let failure = status == 0 ? why ?? .network : nil
            isRequest = true
            failed = status >= 500 || (failure != nil && failure != .abort)
            name = "\(method) \(address.path)"
            fields = [("fita.action", .string("request"))]
            if !page.isEmpty { fields.append(("fita.page", .string(page))) }
            fields += [("http.request.method", .string(method)), ("url.full", .string(address.url))]
            if status != 0 { fields.append(("http.response.status_code", .int(Int64(status)))) }
            if let failure { fields.append(("error.type", .string(failure.rawValue))) }
        }
        self.isRequest = isRequest
        self.failed = failed
        attributes = fields + [("session.id", .string(session))]
    }

    /// What goes through `beforeSend` and the redaction.
    var data: JSON { .object([("name", .string(name)), ("attributes", .object(attributes))]) }

    /// The span as OTLP in JSON. The texts are the ones left by the redaction (`clean`); the ids, the times and whether it
    /// failed are the SDK's own.
    func otlp(_ clean: JSON, _ ids: SpanIds) -> JSON {
        var fields: [(String, JSON)] = [
            ("traceId", .string(ids.trace)), ("spanId", .string(ids.span)), ("parentSpanId", .string("")),
            ("name", .string(clean["name"]?.string ?? "")), ("kind", .int(isRequest ? 3 : 1)),
            ("startTimeUnixNano", DeviceSpan.nanos(start)), ("endTimeUnixNano", DeviceSpan.nanos(start + ms)),
            ("attributes", DeviceSpan.pairs(clean["attributes"]?.members ?? [])),
        ]
        if failed { fields.append(("status", .object([("code", .int(2))]))) }
        return .object(fields)
    }

    /// The request: the queued spans in a single body, with the app on top.
    static func body(_ spans: [String], _ config: Config, os: String) -> String {
        // the app's own texts, which have no cap: the request has one
        let resource = [
            ("fita.device", "app"), ("service.name", config.service), ("service.version", config.release ?? ""),
            ("deployment.environment.name", config.env), ("os.name", os),
        ].map { ($0, JSON.string(String($1.prefix(200)))) }
        return
            #"{"resourceSpans":[{"resource":{"attributes":\#(pairs(resource).text)},"scopeSpans":[{"spans":[\#(spans.joined(separator: ","))]}]}]}"#
    }

    /// OTLP writes a whole number as text. What is empty does not go.
    private static func pairs(_ fields: [(String, JSON)]) -> JSON {
        .array(
            fields.compactMap { key, value in
                let typed: (String, JSON)
                switch value {
                case .null, .string(""): return nil
                case .string: typed = ("stringValue", value)
                case .int: typed = ("intValue", .string(value.text))
                case .double: typed = ("doubleValue", value)
                default: typed = ("stringValue", .string(value.text))
                }
                return .object([("key", .string(key)), ("value", .object([typed]))])
            })
    }

    private static func nanos(_ ms: Double) -> JSON { .string("\(Int64((ms * 1000).rounded()))000") }
}

/// Why a request had no answer (`failures` in `contract/device_spans.json`), from the error iOS gives.
enum RequestFailure: String, CaseIterable {
    case offline, dns, tls, timeout, network, abort

    /// CFNetwork gives the same codes under a domain of its own.
    private static let domains = [NSURLErrorDomain, "kCFErrorDomainCFNetwork"]

    /// What is not on the list is `network`: the connection failed or dropped, or it cannot be told.
    init(_ error: Error) {
        let error = error as NSError
        guard RequestFailure.domains.contains(error.domain) else {
            self = .network
            return
        }
        // by `URLError.Code`: on Linux, some of the `NSURLError…` constants have another number
        switch URLError.Code(rawValue: error.code) {
        case .notConnectedToInternet, .internationalRoamingOff, .callIsActive, .dataNotAllowed:
            self = .offline
        case .cannotFindHost, .dnsLookupFailed:
            self = .dns
        // from the handshake to the client's certificate, and plain HTTP, which App Transport Security does not let out
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
            .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired, RequestFailure.appTransportSecurity:
            self = .tls
        case .timedOut:
            self = .timeout
        case .cancelled, .userCancelledAuthentication:
            self = .abort
        default:
            self = .network
        }
    }

    /// `NSURLErrorAppTransportSecurityRequiresSecureConnection`, which only Apple's Foundation names.
    static let appTransportSecurity = URLError.Code(rawValue: -1022)
}

extension Ids {
    /// Whether a trace goes at this rate (`contract/traces.json`): the last 52 bits of its id against it, the same cut as
    /// every other SDK's.
    static func sampled(_ trace: String, rate: Double) -> Bool {
        if rate >= 1 { return true }
        guard rate > 0, let tail = UInt64(trace.suffix(13), radix: 16) else { return false }
        return Double(tail) / 4_503_599_627_370_496 < rate
    }
}
