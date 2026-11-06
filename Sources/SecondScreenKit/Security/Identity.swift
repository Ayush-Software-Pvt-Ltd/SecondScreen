import CryptoKit
import Foundation

/// This device's long-term X25519 identity key.
///
/// Stored as a 0600 file in the profile's Application Support folder (like an SSH key) rather than in the
/// login keychain: the app is signed with a local certificate, and the legacy keychain would ask for the
/// user's password after every app update.
public final class LocalIdentity: @unchecked Sendable {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }
    public var fingerprint: String { Fingerprint.deviceId(for: publicKey) }

    public init(privateKey: Curve25519.KeyAgreement.PrivateKey) {
        self.privateKey = privateKey
    }

    public static func loadOrCreate(profile: AppProfile = .current) throws -> LocalIdentity {
        try profile.ensureSupportDirectory()
        let url = profile.supportDirectory.appendingPathComponent("identity.key")
        if let data = try? Data(contentsOf: url), data.count == 32,
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return LocalIdentity(privateKey: key)
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let created = FileManager.default.createFile(
            atPath: url.path,
            contents: key.rawRepresentation,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return LocalIdentity(privateKey: key)
    }
}

public enum Fingerprint {
    /// Stable device identifier derived from a public key: first 16 bytes of SHA-256, lowercase hex.
    public static func deviceId(for publicKey: Data) -> String {
        Data(SHA256.hash(data: publicKey).prefix(16)).hexString
    }

    /// Short human-readable form, e.g. "3F9A-C210".
    public static func short(_ deviceId: String) -> String {
        let upper = deviceId.uppercased()
        guard upper.count >= 8 else { return upper }
        return "\(upper.prefix(4))-\(upper.dropFirst(4).prefix(4))"
    }
}

extension Data {
    public var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    public init?(hexString: String) {
        let characters = Array(hexString.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            guard let high = Self.nibble(characters[index]), let low = Self.nibble(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        self.init(bytes)
    }

    private static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
