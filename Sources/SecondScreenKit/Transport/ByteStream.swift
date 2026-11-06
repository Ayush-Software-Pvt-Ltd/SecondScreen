import Foundation
import Network

/// The physical path a connection uses.
public enum LinkKind: String, Codable, Sendable, CaseIterable {
    case loopback
    case thunderbolt
    case ethernet
    case usb
    case wifi
    case other

    public var displayName: String {
        switch self {
        case .loopback: "This Mac"
        case .thunderbolt: "Thunderbolt"
        case .ethernet: "Ethernet"
        case .usb: "USB"
        case .wifi: "Wi-Fi"
        case .other: "Network"
        }
    }

    public var symbolName: String {
        switch self {
        case .loopback: "desktopcomputer"
        case .thunderbolt: "bolt.fill"
        case .ethernet: "cable.connector.horizontal"
        case .usb: "cable.connector"
        case .wifi: "wifi"
        case .other: "network"
        }
    }

    public var isCable: Bool {
        switch self {
        case .thunderbolt, .ethernet, .usb: true
        default: false
        }
    }

    /// Lower is preferred when several paths to the same peer exist.
    public var preference: Int {
        switch self {
        case .loopback: 0
        case .thunderbolt: 1
        case .ethernet: 2
        case .usb: 3
        case .other: 4
        case .wifi: 5
        }
    }

    /// Seconds without any received byte after which a connection is considered dead.
    public var livenessTimeout: Double {
        switch self {
        case .loopback, .thunderbolt, .ethernet, .usb: 2.5
        case .wifi, .other: 4.0
        }
    }

    public static func classify(_ interface: NWInterface?) -> LinkKind {
        guard let interface else { return .other }
        let name = interface.name
        switch interface.type {
        case .loopback:
            return .loopback
        case .wifi:
            return .wifi
        case .wiredEthernet:
            return name.hasPrefix("bridge") ? .thunderbolt : .ethernet
        default:
            if name.hasPrefix("lo") { return .loopback }
            if name.hasPrefix("bridge") { return .thunderbolt }
            return .other
        }
    }
}

/// Callbacks of a byte stream, always invoked on the queue passed to `start`.
public struct ByteStreamHandler: Sendable {
    public var onReady: @Sendable () -> Void
    public var onData: @Sendable (Data) -> Void
    public var onClose: @Sendable (Error?) -> Void

    public init(onReady: @escaping @Sendable () -> Void, onData: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        self.onReady = onReady
        self.onData = onData
        self.onClose = onClose
    }
}

/// A reliable, ordered byte stream (TCP, Noise over TCP, or USB accessory bulk pipes).
public protocol ByteStream: AnyObject, Sendable {
    var linkKind: LinkKind { get }
    var remoteDescription: String { get }
    /// Bytes handed to `write` that have not been accepted by the OS/USB stack yet.
    var pendingWriteBytes: Int { get }
    func start(queue: DispatchQueue, handler: ByteStreamHandler)
    /// Fire-and-forget; failures surface through `onClose`. Safe to call from any thread.
    func write(_ data: Data)
    /// Idempotent. `onClose` is delivered once.
    func close()
}

public enum StreamError: Error, CustomStringConvertible {
    case closed
    case timedOut(String)
    case protocolViolation(String)

    public var description: String {
        switch self {
        case .closed: "Connection closed"
        case .timedOut(let what): "Timed out: \(what)"
        case .protocolViolation(let what): "Protocol violation: \(what)"
        }
    }
}

/// Thread-safe "deliver once" helper for close notifications.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// Returns true the first time it is called.
    func fire() -> Bool {
        lock.withLock {
            if fired { return false }
            fired = true
            return true
        }
    }

    var hasFired: Bool { lock.withLock { fired } }
}
