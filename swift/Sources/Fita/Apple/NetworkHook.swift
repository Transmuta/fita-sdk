#if canImport(ObjectiveC)
import Foundation
import ObjectiveC

/// The `traceparent` in the `URLSession` requests to the app's API (`tracePropagationTargets`), and only in
/// them: sent to another address, it would hand the trace id to someone who is not the app's. It turns on only
/// with a target, and swaps two methods of `NSURLSession` (`dataTaskWithRequest:` and
/// `dataTaskWithRequest:completionHandler:`), which is where `dataTask(with:)` and `URLSession.shared` go
/// through. A request that already has a `traceparent` goes out as it came.
enum NetworkHook {
    private nonisolated(unsafe) static weak var client: Client?
    private nonisolated(unsafe) static var installed = false
    private static let lock = NSLock()

    private typealias Plain = @convention(c) (AnyObject, Selector, NSURLRequest) -> AnyObject
    private typealias WithHandler = @convention(c) (AnyObject, Selector, NSURLRequest, AnyObject?) -> AnyObject

    static func install(_ target: Client) {
        lock.lock()
        defer { lock.unlock() }
        client = target
        guard !installed else { return }
        installed = true

        let plain = NSSelectorFromString("dataTaskWithRequest:")
        if let method = class_getInstanceMethod(URLSession.self, plain) {
            let original = unsafeBitCast(method_getImplementation(method), to: Plain.self)
            let block: @convention(block) (AnyObject, NSURLRequest) -> AnyObject = { session, request in
                original(session, plain, traced(request))
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }

        let withHandler = NSSelectorFromString("dataTaskWithRequest:completionHandler:")
        if let method = class_getInstanceMethod(URLSession.self, withHandler) {
            let original = unsafeBitCast(method_getImplementation(method), to: WithHandler.self)
            let block: @convention(block) (AnyObject, NSURLRequest, AnyObject?) -> AnyObject = { session, request, handler in
                original(session, withHandler, traced(request), handler)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }

    /// The request with the `traceparent`, if it goes to one of the targets; otherwise, the same request.
    private static func traced(_ request: NSURLRequest) -> NSURLRequest {
        guard let url = request.url, request.value(forHTTPHeaderField: "traceparent") == nil,
              let header = client?.traceparent(for: url),
              let copy = request.mutableCopy() as? NSMutableURLRequest
        else { return request }
        copy.setValue(header, forHTTPHeaderField: "traceparent")
        return copy
    }
}
#endif
