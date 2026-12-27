import Foundation
import Network
import SystemConfiguration

struct NetworkPathChangeDetector {
    private var previous: String?

    mutating func changed(to signature: String) -> Bool {
        defer { previous = signature }
        return previous.map { $0 != signature } ?? false
    }
}

/// Observe route and interface events without reading Wi-Fi names or other network configuration values.
@MainActor
final class NetworkChangeMonitor {
    private var monitor: NWPathMonitor?
    private var store: SCDynamicStore?
    private var pathChanges = NetworkPathChangeDetector()
    private var onChange: (() -> Void)?

    func start(onChange: @escaping () -> Void) {
        guard monitor == nil else { return }
        self.onChange = onChange
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status)|\(path.supportsIPv4)|\(path.supportsIPv6)|\(path.supportsDNS)|" +
                path.availableInterfaces.map { "\($0.index):\($0.type)" }.sorted().joined(separator: ",") +
                "|" + path.gateways.map { String(describing: $0) }.sorted().joined(separator: ",")
            Task { @MainActor [weak self] in self?.receivePath(signature) }
        }
        monitor.start(queue: DispatchQueue(label: "ChatGPTProxy.network-path"))

        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "ChatGPTProxy.network-changes" as CFString, { _, _, info in
            guard let info else { return }
            MainActor.assumeIsolated {
                Unmanaged<NetworkChangeMonitor>.fromOpaque(info).takeUnretainedValue().onChange?()
            }
        }, &context)
        if let store {
            // Same-interface Wi-Fi changes, DNS, VPN and default-route updates can leave NWPath unchanged.
            let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6", "State:/Network/Global/DNS", "State:/Network/Global/Proxies"]
            let patterns = ["State:/Network/Interface/[^/]+/(IPv4|IPv6|Link|AirPort)", "State:/Network/Service/[^/]+/(IPv4|IPv6|DNS|PPP|IPSec|VPN)"]
            SCDynamicStoreSetNotificationKeys(store, keys as CFArray, patterns as CFArray)
            SCDynamicStoreSetDispatchQueue(store, DispatchQueue.main)
        }
    }

    private func receivePath(_ signature: String) {
        // NWPathMonitor reports its initial state immediately; this is not a network switch.
        if pathChanges.changed(to: signature) { onChange?() }
    }

    deinit {
        monitor?.cancel()
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
    }
}
