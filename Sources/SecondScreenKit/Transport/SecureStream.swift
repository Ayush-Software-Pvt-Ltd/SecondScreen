import Foundation

/// Noise XX over another ByteStream.
///
/// Wire format: every record is `u16 length (big endian) + body`. The first three records are the Noise
/// handshake messages; after that each body is an AES-GCM transport message carrying up to 65519 plaintext bytes.
/// `onReady` fires only after the handshake completed, and `authentication` then holds the peer's static key.
public final class SecureStream: ByteStream, @unchecked Sendable {
    public struct Authentication: Sendable {
        public let remoteStaticKey: Data
        public let handshakeHash: Data

        public var remoteDeviceId: String { Fingerprint.deviceId(for: remoteStaticKey) }
    }

    static let maxRecordBody = 65535
    static let maxPlaintextPerRecord = maxRecordBody - NoiseCipherState.tagLength

    private let inner: ByteStream
    private let role: NoiseHandshake.Role
    private let handshake: NoiseHandshake
    private let closedFlag = OnceFlag()
    private let sendLock = NSLock()
    private var sendCipher: NoiseCipherState?
    // Receive-side state is only touched on the stream queue.
    private var receiveCipher: NoiseCipherState?
    private var buffer = Data()
    private var handler: ByteStreamHandler?
    private var queue: DispatchQueue?
    private var handshakeTimer: DispatchSourceTimer?
    private let authLock = NSLock()
    private var _authentication: Authentication?

    public var authentication: Authentication? { authLock.withLock { _authentication } }
    public var linkKind: LinkKind { inner.linkKind }
    public var remoteDescription: String { inner.remoteDescription }
    public var pendingWriteBytes: Int { inner.pendingWriteBytes }

    public init(inner: ByteStream, role: NoiseHandshake.Role, identity: LocalIdentity) {
        self.inner = inner
        self.role = role
        self.handshake = NoiseHandshake(role: role, staticKey: identity.privateKey, prologue: WireProtocol.noisePrologue)
    }

    public func start(queue: DispatchQueue, handler: ByteStreamHandler) {
        self.handler = handler
        self.queue = queue
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10)
        timer.setEventHandler { [weak self] in
            guard let self, self.authentication == nil else { return }
            self.fail(StreamError.timedOut("secure handshake"))
        }
        timer.resume()
        handshakeTimer = timer

        inner.start(queue: queue, handler: ByteStreamHandler(
            onReady: { [weak self] in
                guard let self, self.role == .initiator else { return }
                self.sendHandshakeMessage()
            },
            onData: { [weak self] data in
                self?.receive(data)
            },
            onClose: { [weak self] error in
                self?.finish(error)
            }
        ))
    }

    private func sendHandshakeMessage() {
        do {
            let message = try handshake.writeMessage()
            inner.write(Self.record(message))
            if handshake.isComplete { completeHandshake() }
        } catch {
            fail(error)
        }
    }

    private func receive(_ data: Data) {
        guard !closedFlag.hasFired else { return }
        buffer.append(data)
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= 2 {
            let length = Int(buffer[offset]) << 8 | Int(buffer[offset + 1])
            guard buffer.endIndex - offset - 2 >= length else { break }
            let body = buffer.subdata(in: (offset + 2)..<(offset + 2 + length))
            offset += 2 + length
            if !process(record: body) { return }
        }
        buffer = buffer.subdata(in: offset..<buffer.endIndex)
    }

    /// Returns false when the stream failed and processing must stop.
    private func process(record: Data) -> Bool {
        do {
            if var cipher = receiveCipher {
                let plaintext = try cipher.decrypt(ad: Data(), ciphertext: record)
                receiveCipher = cipher
                handler?.onData(plaintext)
                return true
            }
            _ = try handshake.readMessage(record)
            if handshake.isOurTurnToWrite {
                sendHandshakeMessage()
            } else if handshake.isComplete {
                completeHandshake()
            }
            return !closedFlag.hasFired
        } catch {
            fail(error)
            return false
        }
    }

    private func completeHandshake() {
        guard let remoteStatic = handshake.remoteStaticKey, let (send, receive) = try? handshake.split() else {
            fail(NoiseError.handshakeNotComplete)
            return
        }
        sendLock.withLock { sendCipher = send }
        receiveCipher = receive
        authLock.withLock { _authentication = Authentication(remoteStaticKey: remoteStatic, handshakeHash: handshake.handshakeHash) }
        handshakeTimer?.cancel()
        handshakeTimer = nil
        handler?.onReady()
    }

    public func write(_ data: Data) {
        guard !closedFlag.hasFired, !data.isEmpty else { return }
        var output = Data()
        output.reserveCapacity(data.count + (data.count / Self.maxPlaintextPerRecord + 1) * (2 + NoiseCipherState.tagLength))
        let failure: Error? = sendLock.withLock {
            guard var cipher = sendCipher else { return StreamError.protocolViolation("write before handshake") }
            var start = data.startIndex
            do {
                while start < data.endIndex {
                    let end = min(start + Self.maxPlaintextPerRecord, data.endIndex)
                    let ciphertext = try cipher.encrypt(ad: Data(), plaintext: data.subdata(in: start..<end))
                    output.append(UInt8(ciphertext.count >> 8))
                    output.append(UInt8(ciphertext.count & 0xFF))
                    output.append(ciphertext)
                    start = end
                }
                sendCipher = cipher
                // Hand to the inner stream while holding the lock so records stay in nonce order.
                inner.write(output)
                return nil
            } catch {
                return error
            }
        }
        if let failure { fail(failure) }
    }

    public func close() {
        finish(nil)
    }

    private func fail(_ error: Error) {
        finish(error)
    }

    private func finish(_ error: Error?) {
        guard closedFlag.fire() else { return }
        inner.close()
        guard let queue else { return }
        // Notify asynchronously on the stream queue, whichever thread closed the stream.
        queue.async { [self] in
            handshakeTimer?.cancel()
            handshakeTimer = nil
            let handler = self.handler
            self.handler = nil
            handler?.onClose(error)
        }
    }

    static func record(_ body: Data) -> Data {
        var output = Data(capacity: body.count + 2)
        output.append(UInt8(body.count >> 8))
        output.append(UInt8(body.count & 0xFF))
        output.append(body)
        return output
    }
}
