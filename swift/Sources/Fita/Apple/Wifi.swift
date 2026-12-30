#if canImport(Network)
import Dispatch
import Network

/// Whether the device is on Wi-Fi, or on a cable. It looks at the network from the first time somebody asks; until the
/// system answers, it is not.
final class Wifi: @unchecked Sendable {
    static let shared = Wifi()

    private let monitor = NWPathMonitor()

    private init() {
        monitor.start(queue: DispatchQueue(label: "sh.fita.wifi", qos: .utility))
    }

    var isOn: Bool {
        let path = monitor.currentPath
        return path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
    }
}
#endif
