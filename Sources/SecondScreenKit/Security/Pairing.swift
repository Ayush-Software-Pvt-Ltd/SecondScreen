import CryptoKit
import Foundation

/// Numeric-comparison pairing on top of an established Noise channel.
///
/// The display (initiator) commits to its nonce before it learns the host's nonce, so a man in the middle
/// cannot search for keys that make the two 6-digit codes match: each attempt succeeds with probability 10^-6.
///
/// ```
/// display -> host   commit  = SHA256("SecondScreen pairing commit v1" || h || Nd)
/// host    -> display nonce  = Nh
/// display -> host   reveal  = Nd          (host verifies the commitment)
/// both: code = SHA256("SecondScreen pairing code v1" || h || Nd || Nh) mod 10^6
/// both -> confirm(accepted) after the user compared the codes on both screens
/// ```
/// `h` is the Noise handshake hash, which differs between the two halves of any intercepted connection.
public enum PairingCrypto {
    public static let nonceLength = 32

    public static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, nonceLength, &bytes)
        precondition(status == errSecSuccess, "System random number generator failed")
        return Data(bytes)
    }

    public static func commitment(handshakeHash: Data, displayNonce: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("SecondScreen pairing commit v1".utf8))
        hasher.update(data: handshakeHash)
        hasher.update(data: displayNonce)
        return Data(hasher.finalize())
    }

    public static func code(handshakeHash: Data, displayNonce: Data, hostNonce: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("SecondScreen pairing code v1".utf8))
        hasher.update(data: handshakeHash)
        hasher.update(data: displayNonce)
        hasher.update(data: hostNonce)
        let digest = Array(hasher.finalize())
        var value: UInt64 = 0
        for byte in digest.prefix(8) { value = value << 8 | UInt64(byte) }
        return String(format: "%06llu", value % 1_000_000)
    }

    /// "482913" -> "482 913"
    public static func formatted(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}

public enum PairingError: Error, CustomStringConvertible {
    case commitmentMismatch
    case unexpectedMessage(String)
    case rejectedByPeer
    case rejectedLocally
    case timedOut

    public var description: String {
        switch self {
        case .commitmentMismatch: "The other device's pairing data did not match. Someone may be interfering with the connection."
        case .unexpectedMessage(let detail): "Unexpected pairing message: \(detail)"
        case .rejectedByPeer: "Pairing was declined on the other device."
        case .rejectedLocally: "Pairing was declined."
        case .timedOut: "Pairing timed out."
        }
    }
}

/// Pairing state machine for one connection. Not thread-safe: drive it from the connection's queue.
public final class PairingSession {
    public enum Role: Sendable {
        case display // initiator
        case host    // responder
    }

    public enum Event: Equatable {
        case send(PairMessage)
        case showCode(String)
        case paired
        case failed(String)
    }

    public let role: Role
    private let handshakeHash: Data
    private var displayNonce: Data?
    private var hostNonce: Data?
    private var receivedCommitment: Data?
    private var localAccepted = false
    private var remoteAccepted = false
    public private(set) var code: String?
    public private(set) var isFinished = false

    public init(role: Role, handshakeHash: Data) {
        self.role = role
        self.handshakeHash = handshakeHash
    }

    /// The display starts pairing by sending its commitment.
    public func start() -> [Event] {
        guard role == .display else { return [] }
        let nonce = PairingCrypto.randomNonce()
        displayNonce = nonce
        let commitment = PairingCrypto.commitment(handshakeHash: handshakeHash, displayNonce: nonce)
        return [.send(PairMessage(step: .commit, value: commitment.base64EncodedString()))]
    }

    public func handle(_ message: PairMessage) -> [Event] {
        guard !isFinished else { return [] }
        switch (role, message.step) {
        case (.host, .commit):
            guard receivedCommitment == nil, let commitment = decode(message.value), commitment.count == 32 else {
                return fail(.unexpectedMessage("commit"))
            }
            receivedCommitment = commitment
            let nonce = PairingCrypto.randomNonce()
            hostNonce = nonce
            return [.send(PairMessage(step: .nonce, value: nonce.base64EncodedString()))]

        case (.display, .nonce):
            guard hostNonce == nil, let displayNonce, let nonce = decode(message.value), nonce.count == PairingCrypto.nonceLength else {
                return fail(.unexpectedMessage("nonce"))
            }
            hostNonce = nonce
            let code = PairingCrypto.code(handshakeHash: handshakeHash, displayNonce: displayNonce, hostNonce: nonce)
            self.code = code
            return [.send(PairMessage(step: .reveal, value: displayNonce.base64EncodedString())), .showCode(code)]

        case (.host, .reveal):
            guard code == nil, let commitment = receivedCommitment, let hostNonce,
                  let nonce = decode(message.value), nonce.count == PairingCrypto.nonceLength else {
                return fail(.unexpectedMessage("reveal"))
            }
            guard PairingCrypto.commitment(handshakeHash: handshakeHash, displayNonce: nonce) == commitment else {
                return fail(.commitmentMismatch)
            }
            displayNonce = nonce
            let code = PairingCrypto.code(handshakeHash: handshakeHash, displayNonce: nonce, hostNonce: hostNonce)
            self.code = code
            return [.showCode(code)]

        case (_, .confirm):
            guard code != nil else { return fail(.unexpectedMessage("early confirm")) }
            guard message.accepted == true else { return fail(.rejectedByPeer) }
            remoteAccepted = true
            return completeIfReady()

        default:
            return fail(.unexpectedMessage(message.step.rawValue))
        }
    }

    /// Call after the local user compared the codes.
    public func userResponded(accepted: Bool) -> [Event] {
        guard !isFinished, code != nil else { return [] }
        guard accepted else {
            isFinished = true
            return [.send(PairMessage(step: .confirm, accepted: false)), .failed(PairingError.rejectedLocally.description)]
        }
        localAccepted = true
        return [.send(PairMessage(step: .confirm, accepted: true))] + completeIfReady()
    }

    public func cancel(reason: PairingError) -> [Event] {
        fail(reason)
    }

    private func completeIfReady() -> [Event] {
        guard localAccepted, remoteAccepted else { return [] }
        isFinished = true
        return [.paired]
    }

    private func fail(_ error: PairingError) -> [Event] {
        isFinished = true
        return [.failed(error.description)]
    }

    private func decode(_ value: String?) -> Data? {
        value.flatMap { Data(base64Encoded: $0) }
    }
}
