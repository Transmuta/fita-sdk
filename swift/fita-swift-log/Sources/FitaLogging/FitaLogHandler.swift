import Fita
import Logging

extension Fita {
    /// The swift-log handler that sends the logs to Fita: `LoggingSystem.bootstrap(Fita.logHandler)`. To keep seeing
    /// the logs on the console too, combine the two:
    ///
    /// ```swift
    /// LoggingSystem.bootstrap { label in
    ///     MultiplexLogHandler([StreamLogHandler.standardError(label: label), Fita.logHandler(label: label)])
    /// }
    /// ```
    ///
    /// The minimum level is Fita's (`info` in production); the `Logger`'s `label` goes in the `logger` field, and
    /// the metadata becomes fields of the log, through the same redaction.
    public static func logHandler(label: String) -> any LogHandler {
        FitaLogHandler(label: label)
    }
}

/// The handler itself. `Fita.logHandler` is almost always enough.
public struct FitaLogHandler: LogHandler {
    /// The name of the `Logger`, which goes in the `logger` field.
    public let label: String
    /// The fixed metadata of this `Logger`, in every log of its own.
    public var metadata: Logger.Metadata = [:]
    /// Where the metadata of each moment comes from (the order id, for example).
    public var metadataProvider: Logger.MetadataProvider?
    /// swift-log hands over everything, and Fita is the one that filters, by its `logLevel`.
    public var logLevel: Logger.Level = .trace

    /// A handler with the name of the `Logger`. Without `metadataProvider`, the one from `LoggingSystem` applies.
    public init(label: String, metadataProvider: Logger.MetadataProvider? = LoggingSystem.metadataProvider) {
        self.label = label
        self.metadataProvider = metadataProvider
    }

    /// A fixed piece of metadata, by name.
    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    /// What swift-log calls on each log. With the same name, the metadata written in the call wins over the
    /// provider's, and the provider's, over the fixed one.
    public func log(
        level: Logger.Level, message: Logger.Message, metadata explicit: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        var merged = metadata
        if let provided = metadataProvider?.get() { merged.merge(provided) { _, new in new } }
        if let explicit { merged.merge(explicit) { _, new in new } }
        FitaBridge.log(
            level: Self.level(level),
            message: message.description,
            fields: merged.isEmpty ? nil : merged.mapValues(Self.plain),
            logger: label
        )
    }

    /// swift-log's seven levels in Fita's four.
    static func level(_ level: Logger.Level) -> FitaLogLevel {
        switch level {
        case .trace, .debug: return .debug
        case .info, .notice: return .info
        case .warning: return .warn
        case .error, .critical: return .error
        }
    }

    /// The metadata as a plain value, with the list and the dictionary whole: redaction hides `password` in there.
    static func plain(_ value: Logger.Metadata.Value) -> Any {
        switch value {
        case .string(let text): return text
        // the text of an `NSError` is its whole `userInfo`: Fita writes the error its own way
        case .stringConvertible(let item): return item is any Error ? item : item.description
        case .array(let items): return items.map(plain)
        case .dictionary(let map): return map.mapValues(plain)
        }
    }
}
