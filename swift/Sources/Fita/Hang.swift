import FitaCrash
import Foundation

/// The app hang watchdog: a background thread asks the main thread to answer, and if it goes more than
/// `threshold` without answering (2 s by default), reads its stack at that moment and, when it comes back,
/// reports how long it was stuck. A hang counts once, however long it is. With the debugger attached, it does
/// not count: stopping at a breakpoint is not an app hang.
final class HangWatchdog: @unchecked Sendable {
    typealias Report = @Sendable (_ duration: TimeInterval, _ stack: [UInt]) -> Void

    static let defaultThreshold: TimeInterval = 2

    private let threshold: TimeInterval
    private let interval: TimeInterval
    private let target: DispatchQueue
    private let readStack: @Sendable () -> [UInt]
    private let ignore: @Sendable () -> Bool
    private let report: Report
    private let lock = NSLock()
    private var running = false

    init(
        threshold: TimeInterval,
        interval: TimeInterval = 0.5,
        target: DispatchQueue = .main,
        readStack: @escaping @Sendable () -> [UInt] = HangWatchdog.mainThreadStack,
        ignore: @escaping @Sendable () -> Bool = { fita_debugger_attached() != 0 },
        report: @escaping Report
    ) {
        // zero, negative or `NaN`: every answer from the main thread would count as a hang
        self.threshold = threshold > 0 ? threshold.safeDelay : HangWatchdog.defaultThreshold
        self.interval = interval
        self.target = target
        self.readStack = readStack
        self.ignore = ignore
        self.report = report
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        running = true
        let thread = Thread { [self] in self.loop() }
        thread.name = "sh.fita.hang"
        thread.qualityOfService = .utility
        thread.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func loop() {
        while isRunning {
            let answered = DispatchSemaphore(value: 0)
            let asked = DispatchTime.now()
            target.async { answered.signal() }
            if answered.wait(timeout: asked + threshold) == .timedOut {
                let stack = ignore() ? nil : readStack()
                answered.wait()
                let duration = Double(DispatchTime.now().uptimeNanoseconds - asked.uptimeNanoseconds) / 1e9
                if let stack, isRunning { report(duration, stack) }
            }
            Thread.sleep(forTimeInterval: interval)
        }
    }

    static let mainThreadStack: @Sendable () -> [UInt] = {
        var buffer = [UInt](repeating: 0, count: 128)
        let count = buffer.withUnsafeMutableBufferPointer { fita_main_thread_stack($0.baseAddress, 128) }
        return Array(buffer.prefix(count))
    }
}
