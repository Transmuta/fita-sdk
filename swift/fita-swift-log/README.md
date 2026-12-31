# FitaLogging

The [swift-log](https://github.com/apple/swift-log) handler for [Fita](https://fita.sh): the logs the app already writes through `Logger` go to Fita, through the same queue and the same redaction as the `Fita` SDK. It lives in a separate package so that an app that does not use swift-log does not have to download it.

Swift Package Manager: `https://github.com/Transmuta/fita-swift-log`, product `FitaLogging`, with `.upToNextMinor(from: "0.2.0")`. swift-log belongs to the app: this package accepts from 1.6.0 up to, but not including, 2.0.0.

```swift
import Fita
import FitaLogging
import Logging

Fita.start(key: "fita_br_pub_…")
LoggingSystem.bootstrap(Fita.logHandler)

Logger(label: "shop").info("order 88231 confirmed", metadata: ["order": "88231"])
```

To keep seeing them on the console too: `LoggingSystem.bootstrap { MultiplexLogHandler([StreamLogHandler.standardError(label: $0), Fita.logHandler(label: $0)]) }`. The minimum level is Fita's (`info` in production), the `label` goes in the `logger` field and the metadata becomes fields of the log. An error in the metadata (`.stringConvertible(error)`, for an `NSError`) goes with its type, message, code and causes, and without its `userInfo`.
