import Foundation

/// A JSON value in one of the SDK's files. A full disk, or one without permission, does not get in the app's way:
/// the read comes back empty and the write is lost.
enum JSONFile {
    static func read(_ url: URL) -> JSON? {
        FileManager.default.contents(atPath: url.path).flatMap(JSON.parse)
    }

    /// Writes it all at once (a separate file, swapped at the end), creating the folder if it is gone: iOS can clear
    /// `Library/Caches`.
    static func write(_ value: JSON, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(value.text.utf8).write(to: url, options: .atomic)
    }
}

/// The background writing of what the SDK keeps from one launch to the next (the visit, the flags, the crash's
/// scope): a single queue, in the order it was asked for.
final class Disk: Sendable {
    private let queue = DispatchQueue(label: "sh.fita.disk", qos: .utility)

    func async(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    func write(_ value: JSON, to url: URL) {
        async { JSONFile.write(value, to: url) }
    }

    func remove(_ url: URL) {
        async { try? FileManager.default.removeItem(at: url) }
    }

    /// Waits for what has already been asked for to finish.
    func sync() {
        queue.sync {}
    }
}
