import CryptoKit
import Foundation
import Testing
@testable import SecondScreenKit

struct NoiseTests {
    // Vector "Noise_XX_25519_AESGCM_SHA256" from cacophony (haskell-cryptography/cacophony, vectors/cacophony.txt).
    let prologue = Data(hexString: "4a6f686e2047616c74")!
    let initiatorStatic = "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1"
    let initiatorEphemeral = "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"
    let responderStatic = "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"
    let responderEphemeral = "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"
    let expectedHandshakeHash = "1b7aefb1125762aa21a252890d00af54519638b76437444538f9a52f21e2e0dc"
    let messages: [(payload: String, ciphertext: String)] = [
        ("4c756477696720766f6e204d69736573", "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573"),
        ("4d757272617920526f746862617264", "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843757117acceb05bd7a45733bc22015c97a9d0cbaf41b80446d5988ff5127235d76b79eade70f473d6a4ef521fdcbeda5340d01e028ba793fc059f2724a83af05f12dda0448a7621a926b379a92477fd"),
        ("462e20412e20486179656b", "c90f1cf77eba4e50edb038991565e36c9758943a989229b6051244dc4fbecb6946744b401af2ee1a5881b65fbb87fd07cb6a328ececc9ce6ce84c399dc332d4fd521fa4bb7f467ce909395"),
        ("4361726c204d656e676572", "bc3fa77f6aca3e8466d7dc6bea10013e88a6a29add5132b461806c"),
        ("4a65616e2d426170746973746520536179", "250b01074cdfe0df2ecf8ccbf1737b15a2ddb5b52fd9a396604e9c793cee3b3bb9"),
        ("457567656e2042f6686d20766f6e2042617765726b", "449d4d433b3cdc3d02bf6fc881774b9df54366ebcffb9689bb13f14709822cd7ef42bcdb4d"),
    ]

    private func key(_ hex: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(hexString: hex)!)
    }

    @Test func matchesCacophonyVector() throws {
        let initiator = NoiseHandshake(role: .initiator, staticKey: try key(initiatorStatic), prologue: prologue, ephemeralKey: try key(initiatorEphemeral))
        let responder = NoiseHandshake(role: .responder, staticKey: try key(responderStatic), prologue: prologue, ephemeralKey: try key(responderEphemeral))

        for index in 0..<3 {
            let (writer, reader) = index % 2 == 0 ? (initiator, responder) : (responder, initiator)
            let payload = Data(hexString: messages[index].payload)!
            let wire = try writer.writeMessage(payload: payload)
            #expect(wire.hexString == messages[index].ciphertext, "handshake message \(index)")
            #expect(try reader.readMessage(wire) == payload)
        }
        #expect(initiator.isComplete && responder.isComplete)
        #expect(initiator.handshakeHash.hexString == expectedHandshakeHash)
        #expect(responder.handshakeHash.hexString == expectedHandshakeHash)
        #expect(initiator.remoteStaticKey == (try key(responderStatic)).publicKey.rawRepresentation)
        #expect(responder.remoteStaticKey == (try key(initiatorStatic)).publicKey.rawRepresentation)

        var (initiatorSend, initiatorReceive) = try initiator.split()
        var (responderSend, responderReceive) = try responder.split()
        for index in 3..<6 {
            let payload = Data(hexString: messages[index].payload)!
            // Transport messages keep alternating: index 3 is sent by the responder.
            if index % 2 == 0 {
                let wire = try initiatorSend.encrypt(ad: Data(), plaintext: payload)
                #expect(wire.hexString == messages[index].ciphertext, "transport message \(index)")
                #expect(try responderReceive.decrypt(ad: Data(), ciphertext: wire) == payload)
            } else {
                let wire = try responderSend.encrypt(ad: Data(), plaintext: payload)
                #expect(wire.hexString == messages[index].ciphertext, "transport message \(index)")
                #expect(try initiatorReceive.decrypt(ad: Data(), ciphertext: wire) == payload)
            }
        }
    }

    @Test func rejectsTamperedTransportMessage() throws {
        let initiator = NoiseHandshake(role: .initiator, staticKey: .init(), prologue: Data())
        let responder = NoiseHandshake(role: .responder, staticKey: .init(), prologue: Data())
        _ = try responder.readMessage(try initiator.writeMessage())
        _ = try initiator.readMessage(try responder.writeMessage())
        _ = try responder.readMessage(try initiator.writeMessage())
        var (send, _) = try initiator.split()
        var (_, receive) = try responder.split()
        var wire = try send.encrypt(ad: Data(), plaintext: Data("hello".utf8))
        wire[0] ^= 0x01
        #expect(throws: NoiseError.self) { try receive.decrypt(ad: Data(), ciphertext: wire) }
    }

    @Test func differentProloguesFailHandshake() throws {
        let initiator = NoiseHandshake(role: .initiator, staticKey: .init(), prologue: Data("a".utf8))
        let responder = NoiseHandshake(role: .responder, staticKey: .init(), prologue: Data("b".utf8))
        _ = try responder.readMessage(try initiator.writeMessage())
        #expect(throws: NoiseError.self) { try initiator.readMessage(try responder.writeMessage()) }
    }

    @Test func outOfTurnWritesAreRejected() throws {
        let responder = NoiseHandshake(role: .responder, staticKey: .init(), prologue: Data())
        #expect(throws: NoiseError.self) { try responder.writeMessage() }
    }
}
