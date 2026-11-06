import Foundation

/// A Mac this device has paired with (verified by numeric comparison).
public struct PairedPeer: Codable, Sendable, Identifiable, Equatable {
    public var publicKey: Data
    public var name: String
    public var role: PeerRole
    public var pairedAt: Date
    /// "macos" or "android"; absent in records from before tablets could pair (those are Macs).
    public var platform: String?

    public var id: String { Fingerprint.deviceId(for: publicKey) }
    public var isAndroid: Bool { platform == "android" }

    public init(publicKey: Data, name: String, role: PeerRole, platform: String? = nil, pairedAt: Date = Date()) {
        self.publicKey = publicKey
        self.name = name
        self.role = role
        self.platform = platform
        self.pairedAt = pairedAt
    }
}

/// The host user's decision about a cable-connected device (Android over USB, or a developer loopback client).
public struct DeviceApproval: Codable, Sendable, Identifiable, Equatable {
    public var deviceId: String
    public var name: String
    public var allowed: Bool
    public var decidedAt: Date

    public var id: String { deviceId }

    public init(deviceId: String, name: String, allowed: Bool, decidedAt: Date = Date()) {
        self.deviceId = deviceId
        self.name = name
        self.allowed = allowed
        self.decidedAt = decidedAt
    }
}

public extension Notification.Name {
    static let trustStoreDidChange = Notification.Name("app.secondscreen.trustStoreDidChange")
}

/// Persistent list of paired peers and device approvals (JSON, owner-only file permissions).
public final class TrustStore: @unchecked Sendable {
    private struct Contents: Codable {
        var peers: [PairedPeer] = []
        var approvals: [DeviceApproval] = []
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var contents = Contents()

    public init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder.iso8601.decode(Contents.self, from: data) {
            contents = decoded
        }
    }

    public convenience init(profile: AppProfile = .current) {
        try? profile.ensureSupportDirectory()
        self.init(fileURL: profile.supportDirectory.appendingPathComponent("trust.json"))
    }

    public var pairedPeers: [PairedPeer] { lock.withLock { contents.peers } }
    public var approvals: [DeviceApproval] { lock.withLock { contents.approvals } }

    public func pairedPeer(publicKey: Data) -> PairedPeer? {
        lock.withLock { contents.peers.first { $0.publicKey == publicKey } }
    }

    public func pairedPeer(deviceId: String) -> PairedPeer? {
        lock.withLock { contents.peers.first { $0.id == deviceId } }
    }

    public func addPaired(_ peer: PairedPeer) {
        mutate { contents in
            contents.peers.removeAll { $0.publicKey == peer.publicKey }
            contents.peers.append(peer)
        }
    }

    public func removePaired(deviceId: String) {
        mutate { $0.peers.removeAll { $0.id == deviceId } }
    }

    public func approval(deviceId: String) -> DeviceApproval? {
        lock.withLock { contents.approvals.first { $0.deviceId == deviceId } }
    }

    public func setApproval(_ approval: DeviceApproval) {
        mutate { contents in
            contents.approvals.removeAll { $0.deviceId == approval.deviceId }
            contents.approvals.append(approval)
        }
    }

    public func removeApproval(deviceId: String) {
        mutate { $0.approvals.removeAll { $0.deviceId == deviceId } }
    }

    private func mutate(_ change: (inout Contents) -> Void) {
        let data: Data? = lock.withLock {
            change(&contents)
            return try? JSONEncoder.iso8601.encode(contents)
        }
        if let data {
            try? data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        NotificationCenter.default.post(name: .trustStoreDidChange, object: self)
    }
}

extension JSONEncoder {
    static var iso8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
