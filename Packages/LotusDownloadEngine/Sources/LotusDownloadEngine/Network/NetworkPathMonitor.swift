import Foundation
import Network

/// Monitors real-time network reachability, Wi-Fi / Cellular / Wired interfaces, and VPN tunnel state using NWPathMonitor.
public final class NetworkPathMonitor: @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.lotusdownload.network.monitor", qos: .utility)
    private let lock = NSLock()
    private var currentSnapshot: NetworkSnapshot = NetworkSnapshot()
    private var listeners: [UUID: @Sendable (NetworkSnapshot) -> Void] = [:]
    private var isStarted = false
    private var hasSimulatedOverride = false

    public init() {
        self.monitor = NWPathMonitor()
    }

    deinit {
        stop()
    }

    public var snapshot: NetworkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return currentSnapshot
    }

    public func start() {
        lock.lock()
        if isStarted {
            lock.unlock()
            return
        }
        isStarted = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let snap = Self.buildSnapshot(from: path)
            var activeListeners: [@Sendable (NetworkSnapshot) -> Void] = []
            self.lock.lock()
            if self.hasSimulatedOverride {
                self.lock.unlock()
                return
            }
            let changed = (snap != self.currentSnapshot)
            self.currentSnapshot = snap
            if changed {
                activeListeners = Array(self.listeners.values)
            }
            self.lock.unlock()

            for listener in activeListeners {
                listener(snap)
            }
        }
        monitor.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        isStarted = false
        lock.unlock()
        monitor.cancel()
    }

    @discardableResult
    public func addListener(_ handler: @escaping @Sendable (NetworkSnapshot) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        listeners[id] = handler
        let snap = currentSnapshot
        lock.unlock()
        handler(snap)
        return id
    }

    public func removeListener(_ id: UUID) {
        lock.lock()
        listeners.removeValue(forKey: id)
        lock.unlock()
    }

    /// Deterministic snapshot injection for automated testing of network transitions (offline, cellular, Wi-Fi, VPN).
    public func publishSnapshot(_ snap: NetworkSnapshot) {
        var activeListeners: [@Sendable (NetworkSnapshot) -> Void] = []
        lock.lock()
        hasSimulatedOverride = true
        currentSnapshot = snap
        activeListeners = Array(listeners.values)
        lock.unlock()
        for listener in activeListeners {
            listener(snap)
        }
    }

    public func clearPublishedSnapshotOverride() {
        lock.lock()
        hasSimulatedOverride = false
        lock.unlock()
    }

    private static func buildSnapshot(from path: NWPath) -> NetworkSnapshot {
        let isConnected = (path.status == .satisfied)
        let isWiFi = path.usesInterfaceType(.wifi)
        let isCellular = path.usesInterfaceType(.cellular)
        let isWired = path.usesInterfaceType(.wiredEthernet)

        // Detect VPN interfaces (utun / ipsec / ppp / other tunnel interfaces)
        let interfaceNames = path.availableInterfaces.map(\.name)
        let isVPN = path.usesInterfaceType(.other) || interfaceNames.contains { name in
            let lower = name.lowercased()
            return lower.hasPrefix("utun") || lower.hasPrefix("ipsec") || lower.hasPrefix("ppp")
        }

        var parts: [String] = []
        if !isConnected {
            parts.append("Offline")
        } else {
            if isWiFi { parts.append("Wi-Fi") }
            if isWired { parts.append("Ethernet") }
            if isCellular { parts.append("Cellular") }
            if isVPN { parts.append("VPN") }
            if parts.isEmpty { parts.append("Connected") }
        }

        return NetworkSnapshot(
            isConnected: isConnected,
            isWiFi: isWiFi,
            isCellular: isCellular,
            isWired: isWired,
            isVPN: isVPN,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            interfaceDescription: parts.joined(separator: " + ")
        )
    }
}
