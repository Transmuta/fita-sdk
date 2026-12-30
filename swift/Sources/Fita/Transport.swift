import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A request to Fita.
struct Outgoing: Sendable {
    var method = "POST"
    let url: URL
    var headers: [String: String]
    var body: Data
}

/// What to do after a send: it worked, try again (network, 408, 429, 5xx, with `Retry-After` when it comes)
/// or give up (the rest of the 4xx and the redirect, which is not followed).
enum SendResult: Equatable, Sendable {
    case ok(Data)
    case retry(after: TimeInterval?)
    case refused(status: Int, code: String)

    static let maxBackoff: TimeInterval = 5 * 60
}

/// Who carries the requests. The app's is `URLSession`; the tests replace it with a fake one.
protocol Transport: Sendable {
    func send(_ request: Outgoing, completion: @escaping @Sendable (SendResult) -> Void)
}

/// Sending through `URLSession`, in a session of Fita's own: no cookies, no cache, no following redirects (the
/// key does not go to another address) and with a timeout of 10 s.
final class URLSessionTransport: NSObject, Transport, URLSessionTaskDelegate, @unchecked Sendable {
    private let timeout: TimeInterval
    private let created = Locked<URLSession?>(nil)

    /// Built on the first request, by whichever queue gets here first.
    private var session: URLSession {
        created.withLock { session in
            if let session { return session }
            let new = build()
            session = new
            return new
        }
    }

    private func build() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 3
        // the errors go up to 4 at once, and must not hold the logs, the events, the flags and the traces
        configuration.httpMaximumConnectionsPerHost = Lane.errorsAtOnce + 4
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    init(timeout: TimeInterval = 10) {
        self.timeout = timeout
    }

    func send(_ request: Outgoing, completion: @escaping @Sendable (SendResult) -> Void) {
        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if !request.body.isEmpty { urlRequest.httpBody = request.body }
        let task = session.dataTask(with: urlRequest) { data, response, error in
            completion(URLSessionTransport.result(data: data, response: response, error: error))
        }
        task.resume()
    }

    static func result(data: Data?, response: URLResponse?, error: Error?) -> SendResult {
        guard let http = response as? HTTPURLResponse else { return .retry(after: nil) }
        let status = http.statusCode
        if (300..<400).contains(status) { return .refused(status: status, code: "redirect") }
        if error != nil { return .retry(after: nil) }
        if (200..<300).contains(status) { return .ok(data ?? Data()) }
        if status == 408 || status == 429 || (status >= 500 && status != 501) {
            return .retry(after: retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
        }
        return .refused(status: status, code: refusalCode(data, status: status))
    }

    static func retryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        var seconds: TimeInterval?
        if let number = Double(header) {
            seconds = number
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            seconds = formatter.date(from: header).map { $0.timeIntervalSince(now) }
        }
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return min(seconds, SendResult.maxBackoff)
    }

    static func refusalCode(_ data: Data?, status: Int) -> String {
        if let data, data.count <= 4096, let code = JSON.parse(data)?["error"]?["code"]?.string {
            return String(code.prefix(64))
        }
        return "http_\(status)"
    }

    // The redirect is not followed: the 3xx answer comes back as it is, and becomes a rejection.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
