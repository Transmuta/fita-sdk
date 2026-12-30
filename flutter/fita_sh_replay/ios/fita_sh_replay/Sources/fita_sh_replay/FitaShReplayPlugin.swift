import Darwin
import Flutter
import Foundation
import Network

/// What the session recording needs from iOS: drawing the blocks into a JPEG, and how the device is. Everything runs in a
/// queue of its own, one call at a time and never on the main thread.
public final class FitaShReplayPlugin: NSObject, FlutterPlugin {
    private let queue = DispatchQueue(label: "sh.fita.flutter.replay", qos: .utility, autoreleaseFrequency: .workItem)
    private let painter = Painter()

    public static func register(with registrar: FlutterPluginRegistrar) {
        let messenger = registrar.messenger()
        // the pixels of a piece that shows may be a few MB: reading them out of the message is not for the main thread
        let channel = FlutterMethodChannel(
            name: "sh.fita/flutter_replay", binaryMessenger: messenger, codec: FlutterStandardMethodCodec.sharedInstance(),
            taskQueue: messenger.makeBackgroundTaskQueue?())
        registrar.addMethodCallDelegate(FitaShReplayPlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let reply = Reply(result)
        switch call.method {
        case "draw":
            guard let order = Order(call.arguments) else {
                return reply.send(FlutterError(code: "fita", message: nil, details: nil))
            }
            queue.async { reply.send(self.draw(order)) }
        case "secret":
            // no app can protect a window from screenshots on iOS
            reply.send(false)
        case "wifi":
            Wifi.ask(on: queue) { reply.send($0) }
        default:
            reply.send(FlutterMethodNotImplemented)
        }
    }

    private func draw(_ order: Order) -> [String: Any] {
        let from = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let file = painter.paint(
            width: order.width, height: order.height, blocks: order.blocks, pieces: order.pieces, always: order.always)
        let process = ProcessInfo.processInfo
        let heat = process.thermalState
        var out: [String: Any] = [
            "calm": process.isLowPowerModeEnabled || heat != .nominal,
            "hot": heat == .serious || heat == .critical,
        ]
        if let file { out["picture"] = FlutterStandardTypedData(bytes: file) }
        out["ms"] = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - from) / 1_000_000
        return out
    }
}

/// What Dart asks to be drawn.
private struct Order: @unchecked Sendable {
    let width: Int
    let height: Int
    let blocks: [Int32]
    let pieces: [Piece]
    let always: Bool

    /// `nil` when something is missing.
    init?(_ arguments: Any?) {
        guard let all = arguments as? [String: Any], let width = all["width"] as? Int, let height = all["height"] as? Int,
            let blocks = all["blocks"] as? FlutterStandardTypedData, blocks.type == .int32
        else { return nil }
        self.width = width
        self.height = height
        // the bytes of the message may begin at any address: a copy
        var numbers = [Int32](repeating: 0, count: blocks.data.count / 4)
        numbers.withUnsafeMutableBytes { _ = blocks.data.copyBytes(to: $0) }
        self.blocks = numbers
        always = all["always"] as? Bool ?? false
        pieces = (all["pieces"] as? [[String: Any]] ?? []).compactMap { piece in
            guard let index = piece["index"] as? Int, let width = piece["width"] as? Int, let height = piece["height"] as? Int,
                let pixels = piece["pixels"] as? FlutterStandardTypedData
            else { return nil }
            return Piece(index: index, width: width, height: height, pixels: pixels.data)
        }
    }
}

/// Whether the device is on Wi-Fi, or on a cable.
private enum Wifi {
    /// iOS only says it to who listens: it listens until the first answer.
    static func ask(on queue: DispatchQueue, _ tell: @escaping (Bool) -> Void) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            // the monitor lives for as long as this does
            monitor.pathUpdateHandler = nil
            monitor.cancel()
            tell(path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)))
        }
        monitor.start(queue: queue)
    }
}

/// The answer to Dart, which may be given from any thread, and only once.
private final class Reply: @unchecked Sendable {
    private let lock = NSLock()
    private var result: FlutterResult?

    init(_ result: @escaping FlutterResult) {
        self.result = result
    }

    func send(_ value: Any?) {
        lock.lock()
        let result = self.result
        self.result = nil
        lock.unlock()
        result?(value)
    }
}
