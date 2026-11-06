import CryptoKit
import Foundation

// An implementation of the Noise Protocol Framework (revision 34), pattern XX,
// with X25519, AES-256-GCM and SHA-256: "Noise_XX_25519_AESGCM_SHA256".
// Verified against the cacophony test vectors (see NoiseTests).

public enum NoiseError: Error, CustomStringConvertible {
    case decryptionFailed
    case malformedMessage(String)
    case wrongTurn
    case handshakeNotComplete
    case nonceExhausted

    public var description: String {
        switch self {
        case .decryptionFailed: "Decryption failed (wrong key or tampered data)"
        case .malformedMessage(let detail): "Malformed handshake message: \(detail)"
        case .wrongTurn: "Handshake message out of turn"
        case .handshakeNotComplete: "Handshake not complete"
        case .nonceExhausted: "Nonce exhausted"
        }
    }
}

public struct NoiseCipherState: Sendable {
    public static let tagLength = 16
    private var key: SymmetricKey?
    private var nonce: UInt64 = 0

    public init(key: SymmetricKey? = nil) {
        self.key = key
    }

    public var hasKey: Bool { key != nil }

    public mutating func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: Self.makeNonce(nonce), authenticating: ad)
        nonce += 1
        // sealed.ciphertext can be a slice with a non-zero start index; build a fresh zero-based buffer.
        var output = Data(capacity: plaintext.count + Self.tagLength)
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    public mutating func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce < UInt64.max else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= Self.tagLength else { throw NoiseError.decryptionFailed }
        let body = ciphertext.prefix(ciphertext.count - Self.tagLength)
        let tag = ciphertext.suffix(Self.tagLength)
        do {
            let box = try AES.GCM.SealedBox(nonce: Self.makeNonce(nonce), ciphertext: body, tag: tag)
            let plaintext = try AES.GCM.open(box, using: key, authenticating: ad)
            nonce += 1
            return plaintext
        } catch {
            throw NoiseError.decryptionFailed
        }
    }

    /// Noise AESGCM nonce: 32 bits of zeros followed by the 64-bit counter, big endian.
    private static func makeNonce(_ counter: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        // A 12-byte value is always a valid GCM nonce.
        return try! AES.GCM.Nonce(data: bytes)
    }
}

struct NoiseSymmetricState {
    private(set) var chainingKey: Data
    private(set) var hash: Data
    var cipher = NoiseCipherState()

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        if name.count <= SHA256.byteCount {
            hash = name + Data(repeating: 0, count: SHA256.byteCount - name.count)
        } else {
            hash = Data(SHA256.hash(data: name))
        }
        chainingKey = hash
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (newChainingKey, tempKey) = Self.hkdf(chainingKey, inputKeyMaterial)
        chainingKey = newChainingKey
        cipher = NoiseCipherState(key: SymmetricKey(data: tempKey))
    }

    mutating func mixHash(_ data: Data) {
        var hasher = SHA256()
        hasher.update(data: hash)
        hasher.update(data: data)
        hash = Data(hasher.finalize())
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encrypt(ad: hash, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decrypt(ad: hash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    func split() -> (NoiseCipherState, NoiseCipherState) {
        let (first, second) = Self.hkdf(chainingKey, Data())
        return (NoiseCipherState(key: SymmetricKey(data: first)), NoiseCipherState(key: SymmetricKey(data: second)))
    }

    static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Noise HKDF with two outputs.
    static func hkdf(_ chainingKey: Data, _ inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = hmac(key: chainingKey, data: inputKeyMaterial)
        let output1 = hmac(key: tempKey, data: Data([0x01]))
        let output2 = hmac(key: tempKey, data: output1 + Data([0x02]))
        return (output1, output2)
    }
}

/// Noise XX handshake:
/// ```
/// -> e
/// <- e, ee, s, es
/// -> s, se
/// ```
public final class NoiseHandshake {
    public enum Role: Sendable {
        case initiator
        case responder
    }

    public static let protocolName = "Noise_XX_25519_AESGCM_SHA256"
    static let keyLength = 32

    public let role: Role
    private var symmetric: NoiseSymmetricState
    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    private var ephemeralKey: Curve25519.KeyAgreement.PrivateKey?
    private let presetEphemeralKey: Curve25519.KeyAgreement.PrivateKey?
    private var remoteEphemeral: Data?
    public private(set) var remoteStaticKey: Data?
    private var messageIndex = 0

    /// - Parameter ephemeralKey: Only for test vectors. Production code lets the handshake generate a fresh key.
    public init(role: Role, staticKey: Curve25519.KeyAgreement.PrivateKey, prologue: Data, ephemeralKey: Curve25519.KeyAgreement.PrivateKey? = nil) {
        self.role = role
        self.staticKey = staticKey
        self.presetEphemeralKey = ephemeralKey
        symmetric = NoiseSymmetricState(protocolName: Self.protocolName)
        symmetric.mixHash(prologue)
    }

    public var isComplete: Bool { messageIndex >= 3 }

    /// Hash of the whole handshake transcript; identical on both sides only when no one is in the middle.
    public var handshakeHash: Data { symmetric.hash }

    public var isOurTurnToWrite: Bool {
        guard !isComplete else { return false }
        let initiatorWrites = messageIndex % 2 == 0
        return (role == .initiator) == initiatorWrites
    }

    public func writeMessage(payload: Data = Data()) throws -> Data {
        guard isOurTurnToWrite else { throw NoiseError.wrongTurn }
        var output = Data()
        switch messageIndex {
        case 0:
            let ephemeral = presetEphemeralKey ?? Curve25519.KeyAgreement.PrivateKey()
            ephemeralKey = ephemeral
            output.append(ephemeral.publicKey.rawRepresentation)
            symmetric.mixHash(ephemeral.publicKey.rawRepresentation)
        case 1:
            let ephemeral = presetEphemeralKey ?? Curve25519.KeyAgreement.PrivateKey()
            ephemeralKey = ephemeral
            output.append(ephemeral.publicKey.rawRepresentation)
            symmetric.mixHash(ephemeral.publicKey.rawRepresentation)
            symmetric.mixKey(try dh(ephemeral, remoteEphemeral))                 // ee
            output.append(try symmetric.encryptAndHash(staticKey.publicKey.rawRepresentation)) // s
            symmetric.mixKey(try dh(staticKey, remoteEphemeral))                 // es (responder side)
        case 2:
            output.append(try symmetric.encryptAndHash(staticKey.publicKey.rawRepresentation)) // s
            symmetric.mixKey(try dh(staticKey, remoteEphemeral))                 // se (initiator side)
        default:
            throw NoiseError.wrongTurn
        }
        output.append(try symmetric.encryptAndHash(payload))
        messageIndex += 1
        return output
    }

    public func readMessage(_ message: Data) throws -> Data {
        guard !isComplete, !isOurTurnToWrite else { throw NoiseError.wrongTurn }
        var reader = ByteReader(message)
        switch messageIndex {
        case 0:
            let ephemeral = try read(&reader, count: Self.keyLength, what: "ephemeral key")
            remoteEphemeral = ephemeral
            symmetric.mixHash(ephemeral)
        case 1:
            let ephemeral = try read(&reader, count: Self.keyLength, what: "ephemeral key")
            remoteEphemeral = ephemeral
            symmetric.mixHash(ephemeral)
            symmetric.mixKey(try dh(ephemeralKey, ephemeral))                    // ee
            let encryptedStatic = try read(&reader, count: Self.keyLength + NoiseCipherState.tagLength, what: "static key")
            let remoteStatic = try symmetric.decryptAndHash(encryptedStatic)    // s
            remoteStaticKey = remoteStatic
            symmetric.mixKey(try dh(ephemeralKey, remoteStatic))                 // es (initiator side)
        case 2:
            let encryptedStatic = try read(&reader, count: Self.keyLength + NoiseCipherState.tagLength, what: "static key")
            let remoteStatic = try symmetric.decryptAndHash(encryptedStatic)    // s
            remoteStaticKey = remoteStatic
            symmetric.mixKey(try dh(ephemeralKey, remoteStatic))                 // se (responder side)
        default:
            throw NoiseError.wrongTurn
        }
        let payload = try symmetric.decryptAndHash(reader.readRemaining())
        messageIndex += 1
        return payload
    }

    /// Transport cipher states after the handshake: one for sending, one for receiving.
    public func split() throws -> (send: NoiseCipherState, receive: NoiseCipherState) {
        guard isComplete else { throw NoiseError.handshakeNotComplete }
        let (initiatorToResponder, responderToInitiator) = symmetric.split()
        return role == .initiator
            ? (initiatorToResponder, responderToInitiator)
            : (responderToInitiator, initiatorToResponder)
    }

    private func read(_ reader: inout ByteReader, count: Int, what: String) throws -> Data {
        do {
            return try reader.readData(count: count)
        } catch {
            throw NoiseError.malformedMessage("missing \(what)")
        }
    }

    private func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey?, _ publicKey: Data?) throws -> Data {
        guard let privateKey, let publicKey else { throw NoiseError.malformedMessage("missing key for DH") }
        do {
            let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let secret = try privateKey.sharedSecretFromKeyAgreement(with: remote)
            return secret.withUnsafeBytes { Data($0) }
        } catch {
            throw NoiseError.malformedMessage("invalid public key")
        }
    }
}
