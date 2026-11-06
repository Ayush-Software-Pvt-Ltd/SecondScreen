import CryptoKit
import Foundation
import Network
import Testing
@testable import SecondScreenKit

/// Real loopback TCP + Noise + framing, exactly as two Macs use it.
@Suite(.serialized)
struct SecureConnectionTests {
    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var messages: [WireMessage] = []
        var serverAuth: SecureStream.Authentication?
        var clientAuth: SecureStream.Authentication?
        var closed = 0
        var connections: [MessageConnection] = []
    }

    @Test func encryptedRoundTripAndMutualAuthentication() async throws {
        let serverIdentity = LocalIdentity(privateKey: .init())
        let clientIdentity = LocalIdentity(privateKey: .init())
        let queue = DispatchQueue(label: "test.secure")
        let recorder = Recorder()

        let listener = try NWListener(using: TCPStream.makeParameters(), on: .any)
        listener.newConnectionHandler = { connection in
            let stream = SecureStream(inner: TCPStream(accepted: connection), role: .responder, identity: serverIdentity)
            let server = MessageConnection(stream: stream, queue: queue)
            server.onReady = { recorder.lock.withLock { recorder.serverAuth = server.authentication } }
            server.onMessage = { message in
                recorder.lock.withLock { recorder.messages.append(message) }
                server.send(.bye, message.payload) // echo back
            }
            recorder.lock.withLock { recorder.connections.append(server) }
            server.start()
        }
        let ready = AsyncStream<UInt16> { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port); continuation.finish() }
            }
        }
        listener.start(queue: queue)
        var iterator = ready.makeAsyncIterator()
        let port = try #require(await iterator.next())

        let clientStream = SecureStream(
            inner: TCPStream(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), interface: nil),
            role: .initiator,
            identity: clientIdentity
        )
        let client = MessageConnection(stream: clientStream, queue: queue)
        let echoes = Recorder()
        client.onReady = {
            recorder.lock.withLock { recorder.clientAuth = client.authentication }
            // A payload larger than one Noise record (64 KiB) to exercise record splitting.
            client.send(.hello, Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) }))
            client.send(.stats, Data("small".utf8))
        }
        client.onMessage = { message in echoes.lock.withLock { echoes.messages.append(message) } }
        client.start()

        for _ in 0..<100 where echoes.lock.withLock({ echoes.messages.count }) < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let received = echoes.lock.withLock { echoes.messages }
        #expect(received.count == 2)
        #expect(received.first?.payload.count == 200_000)
        #expect(received.first?.payload == Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) }))
        #expect(received.last?.payload == Data("small".utf8))

        let (serverAuth, clientAuth) = recorder.lock.withLock { (recorder.serverAuth, recorder.clientAuth) }
        #expect(serverAuth?.remoteStaticKey == clientIdentity.publicKey, "server learned the client's identity")
        #expect(clientAuth?.remoteStaticKey == serverIdentity.publicKey, "client learned the server's identity")
        #expect(serverAuth?.handshakeHash == clientAuth?.handshakeHash, "both sides agree on the transcript")

        client.close()
        listener.cancel()
    }
}
