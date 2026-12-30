#if canImport(ObjectiveC)
import Foundation
import ObjectiveC

/// The `URLSession` requests of the app, in two parts:
///
///   - the `traceparent` in the ones to its API (`tracePropagationTargets`), and only in them (sent to another address, it
///     would hand the trace id to someone who is not the app's). A header only goes in before the task exists: the four
///     methods of `NSURLSession` that make a data task are swapped, with a request or only an address, with a handler or
///     without. The ones with an address do not always go through the others. A request that already has a `traceparent`
///     goes out as it came;
///   - with the device traces on, each request measured, wherever it goes. Every kind of task begins in `resume`, the ones
///     the `async` methods, the uploads and the downloads make included: it is swapped in the classes the tasks really have,
///     which are asked to the tasks themselves and not named here. The end comes from the task's state (`TaskWatch`).
///
/// Each part is there only while it is wanted.
enum NetworkHook {
    private nonisolated(unsafe) static weak var client: Client?
    private nonisolated(unsafe) static var creation: [String: Swizzle] = [:]
    private nonisolated(unsafe) static var resumes: [Int: Swizzle] = [:]
    private static let lock = NSLock()

    private typealias Plain = @convention(c) (AnyObject, Selector, NSURLRequest) -> AnyObject
    private typealias WithHandler = @convention(c) (AnyObject, Selector, NSURLRequest, AnyObject?) -> AnyObject
    private typealias FromURL = @convention(c) (AnyObject, Selector, NSURL) -> AnyObject
    private typealias FromURLWithHandler = @convention(c) (AnyObject, Selector, NSURL, AnyObject?) -> AnyObject
    private typealias Resume = @convention(c) (AnyObject, Selector) -> Void

    /// Puts the hooks, or takes them out, by what the client has to see now.
    static func follow(_ target: Client) {
        lock.lock()
        defer { lock.unlock() }
        guard target.watchesRequests || client === target || client == nil else { return }
        if target.watchesRequests {
            client = target
            swapCreation()
        } else {
            creation = creation.filter { !$0.value.undo() }
        }
        if target.measuresTraces {
            swapResume()
        } else {
            resumes = resumes.filter { !$0.value.undo() }
        }
    }

    private static func swapCreation() {
        swap("dataTaskWithRequest:") { selector, before in
            let original = unsafeBitCast(before, to: Plain.self)
            let block: @convention(block) (AnyObject, NSURLRequest) -> AnyObject = { session, request in
                let (request, call) = seen(request)
                return measured(original(session, selector, request), call)
            }
            return block
        }
        swap("dataTaskWithRequest:completionHandler:") { selector, before in
            let original = unsafeBitCast(before, to: WithHandler.self)
            let block: @convention(block) (AnyObject, NSURLRequest, AnyObject?) -> AnyObject = { session, request, handler in
                let (request, call) = seen(request)
                return measured(original(session, selector, request, handler), call)
            }
            return block
        }
        swap("dataTaskWithURL:") { selector, before in
            let original = unsafeBitCast(before, to: FromURL.self)
            let block: @convention(block) (AnyObject, NSURL) -> AnyObject = { session, url in
                let (request, call) = seen(url, session)
                guard let request, let (make, name) = method("dataTaskWithRequest:", of: session) else {
                    return measured(original(session, selector, url), call)
                }
                return measured(unsafeBitCast(make, to: Plain.self)(session, name, request), call)
            }
            return block
        }
        swap("dataTaskWithURL:completionHandler:") { selector, before in
            let original = unsafeBitCast(before, to: FromURLWithHandler.self)
            let block: @convention(block) (AnyObject, NSURL, AnyObject?) -> AnyObject = { session, url, handler in
                let (request, call) = seen(url, session)
                guard let request, let (make, name) = method("dataTaskWithRequest:completionHandler:", of: session) else {
                    return measured(original(session, selector, url, handler), call)
                }
                return measured(unsafeBitCast(make, to: WithHandler.self)(session, name, request, handler), call)
            }
            return block
        }
    }

    private static func method(_ name: String, of session: AnyObject) -> (IMP, Selector)? {
        let selector = NSSelectorFromString(name)
        return class_getMethodImplementation(object_getClass(session), selector).map { ($0, selector) }
    }

    /// The classes with a `resume` of their own, from the ones of a data, an upload and a download task up. The tasks never
    /// go out.
    nonisolated(unsafe) static let resumeClasses: [AnyClass] = {
        guard let url = URL(string: "https://fita.invalid") else { return [] }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let tasks: [URLSessionTask] = [
            session.dataTask(with: url), session.uploadTask(with: URLRequest(url: url), from: Data()), session.downloadTask(with: url),
        ]
        var found: [AnyClass] = []
        for task in tasks {
            var chain: [AnyClass] = []
            var next: AnyClass? = object_getClass(task)
            while let type = next {
                chain.append(type)
                next = class_getSuperclass(type)
            }
            let implementations = chain.map { class_getInstanceMethod($0, #selector(URLSessionTask.resume)).map(method_getImplementation) }
            for index in TaskSight.owners(implementations) where !found.contains(where: { $0 == chain[index] }) {
                found.append(chain[index])
            }
        }
        return found
    }()

    private static func swapResume() {
        let selector = #selector(URLSessionTask.resume)
        for (index, type) in resumeClasses.enumerated() where resumes[index] == nil {
            resumes[index] = Swizzle(type, selector) { before in
                let original = unsafeBitCast(before, to: Resume.self)
                let block: @convention(block) (AnyObject) -> Void = { task in
                    if let task = task as? URLSessionTask { resuming(task) }
                    original(task, selector)
                }
                return block
            }
        }
    }

    /// A task is about to go out. The ones created by the two methods above are already followed.
    private static func resuming(_ task: URLSessionTask) {
        if let watch = TaskWatch.of(task) {
            watch.resuming()
            return
        }
        guard let client, client.measuresTraces,
            TaskSight.begins(
                // the upload ones are data tasks; a socket or a stream has no end to wait for
                isTransfer: task is URLSessionDataTask || task is URLSessionDownloadTask, state: TaskState(task.state),
                bytesMoved: task.countOfBytesSent + task.countOfBytesReceived),
            let request = task.currentRequest ?? task.originalRequest, let url = request.url
        else { return }
        let given = request.value(forHTTPHeaderField: "traceparent")
        guard let call = client.request(request.httpMethod ?? "GET", url, given: given).call else { return }
        TaskWatch.attach(call, to: task)?.resuming()
    }

    private static func swap(_ name: String, _ make: (Selector, IMP) -> Any) {
        guard creation[name] == nil else { return }
        let selector = NSSelectorFromString(name)
        creation[name] = Swizzle(URLSession.self, selector) { make(selector, $0) }
    }

    /// The request with the `traceparent`, if it goes to one of the targets (otherwise, the same request), and who
    /// measures it.
    private static func seen(_ request: NSURLRequest) -> (NSURLRequest, Tracing.Call?) {
        guard let url = request.url, let client else { return (request, nil) }
        let given = request.value(forHTTPHeaderField: "traceparent")
        let (header, call) = client.request(request.httpMethod ?? "GET", url, given: given)
        guard let header, let copy = request.mutableCopy() as? NSMutableURLRequest else { return (request, call) }
        copy.setValue(header, forHTTPHeaderField: "traceparent")
        return (copy, call)
    }

    /// For who gave only the address: the request with the `traceparent`, with what the session says of its requests, or
    /// `nil` when there is nothing to put in it.
    private static func seen(_ url: NSURL, _ session: AnyObject) -> (NSURLRequest?, Tracing.Call?) {
        let how = (session as? URLSession)?.configuration
        let plain = NSURLRequest(
            url: url as URL, cachePolicy: how?.requestCachePolicy ?? .useProtocolCachePolicy, timeoutInterval: how?.timeoutIntervalForRequest ?? 60)
        let (request, call) = seen(plain)
        return (request === plain ? nil : request, call)
    }

    private static func measured(_ task: AnyObject, _ call: Tracing.Call?) -> AnyObject {
        if let call, let task = task as? URLSessionTask { TaskWatch.attach(call, to: task) }
        return task
    }
}

/// Follows a task by its `state`, which `URLSessionTask` lets be observed: neither the app's delegate nor its handler is
/// touched. It lives as long as the task.
private final class TaskWatch: @unchecked Sendable {
    private nonisolated(unsafe) static var key: UInt8 = 0
    private static let lock = NSLock()

    private let call: Locked<Tracing.Call>
    private var observation: NSKeyValueObservation?

    private init(_ call: Tracing.Call) {
        self.call = Locked(call)
    }

    static func of(_ task: URLSessionTask) -> TaskWatch? { objc_getAssociatedObject(task, &key) as? TaskWatch }

    @discardableResult
    static func attach(_ call: Tracing.Call, to task: URLSessionTask) -> TaskWatch? {
        lock.lock()
        defer { lock.unlock() }
        // one of the two methods that create a task calls the other: the ids in the header are the outer one's
        if let watch = of(task) {
            watch.call.withLock { $0 = call }
            return watch
        }
        let watch = TaskWatch(call)
        watch.observation = task.observe(\.state) { [weak watch] task, _ in watch?.changed(task) }
        objc_setAssociatedObject(task, &key, watch, .OBJC_ASSOCIATION_RETAIN)
        return watch
    }

    /// Only the first time counts.
    func resuming() { call.withLock { $0 }.began() }

    private func changed(_ task: URLSessionTask) {
        guard let state = TaskState(task.state) else { return }
        call.withLock { $0 }.changed(to: state, status: (task.response as? HTTPURLResponse)?.statusCode, error: task.error)
    }
}

extension TaskState {
    /// `nil`: a state iOS has not got yet.
    fileprivate init?(_ state: URLSessionTask.State) {
        switch state {
        case .running: self = .running
        case .suspended: self = .suspended
        case .canceling: self = .canceling
        case .completed: self = .completed
        @unknown default: return nil
        }
    }
}
#endif
