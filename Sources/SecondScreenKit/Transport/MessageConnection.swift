import Foundation

/// A framed message channel over a ByteStream with heartbeats, liveness detection and clock sync.
///
/// All callbacks run on `queue`. Set them before calling `start()`.
public final class MessageConnection: @unchecked Sendable, Identifiable {
    public let id = UUID()
    public let stream: ByteStream
    public let queue: DispatchQueue

    public var onReady: (() -> Void)?
    public var onMessage: ((WireMessage) -> Void)?
    public var onClose: ((Error?) -> Void)?

    /// Remote peer's HELLO, once received (set by the owner).
    public var peerHello: HelloMessage?

    /// When true, nothing (not even heartbeats) is sent until the peer sent its first message, and the liveness
    /// timeout only starts then. Used for USB accessories: the tablet app may take a while to open the
    /// connection, and writes to an accessory nobody reads would block and fail.
    public var waitsForPeer = false
    /// How long a `waitsForPeer` connection waits for the first message before giving up.
    public var firstMessageTimeout: Double = 60
    private var receivedAnything = false

    // Queue-confined state.
    private var decoder = FrameDecoder()
    private var heartbeat: DispatchSourceTimer?
    private var lastReceivedAt: UInt64 = MonotonicClock.nanoseconds()
    public private(set) var clock = ClockSync()
    public private(set) var isReady = false
    private let closed = OnceFlag()
    private let log = AppLog("Connection")

    public var linkKind: LinkKind { stream.linkKind }
    public var pendingWriteBytes: Int { stream.pendingWriteBytes }

    /// Noise authentication data when the stream is encrypted.
    public var authentication: SecureStream.Authentication? { (stream as? SecureStream)?.authentication }

    public init(stream: ByteStream, queue: DispatchQueue) {
        self.stream = stream
        self.queue = queue
    }

    public func start() {
        stream.start(queue: queue, handler: ByteStreamHandler(
            onReady: { [weak self] in self?.handleReady() },
            onData: { [weak self] data in self?.handleData(data) },
            onClose: { [weak self] error in self?.handleClose(error) }
        ))
    }

    private func handleReady() {
        isReady = true
        lastReceivedAt = MonotonicClock.nanoseconds()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.5, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        heartbeat = timer
        onReady?()
    }

    private func tick() {
        let now = MonotonicClock.nanoseconds()
        let silence = Double(now - lastReceivedAt) / 1_000_000_000
        if waitsForPeer, !receivedAnything {
            if silence > firstMessageTimeout {
                close(error: StreamError.timedOut("waiting for the device to open the connection"))
            }
            return
        }
        if silence > stream.linkKind.livenessTimeout {
            log.warning("No data from \(stream.remoteDescription) for \(String(format: "%.1f", silence)) s; closing")
            close(error: StreamError.timedOut("peer stopped responding"))
            return
        }
        send(.ping, PingMessage(sentAt: now).serialized())
    }

    private func handleData(_ data: Data) {
        lastReceivedAt = MonotonicClock.nanoseconds()
        receivedAnything = true
        decoder.append(data)
        do {
            while let message = try decoder.next() {
                switch message.type {
                case .ping:
                    let ping = try PingMessage.parse(message.payload)
                    send(.pong, PongMessage(pingSentAt: ping.sentAt, respondedAt: MonotonicClock.nanoseconds()).serialized())
                case .pong:
                    let pong = try PongMessage.parse(message.payload)
                    clock.add(pingSentAt: pong.pingSentAt, remoteRespondedAt: pong.respondedAt, receivedAt: MonotonicClock.nanoseconds())
                default:
                    onMessage?(message)
                }
                if closed.hasFired { return }
            }
        } catch {
            close(error: error)
        }
    }

    private func handleClose(_ error: Error?) {
        guard closed.fire() else { return }
        heartbeat?.cancel()
        heartbeat = nil
        isReady = false
        let callback = onClose
        onClose = nil
        onMessage = nil
        onReady = nil
        callback?(error)
    }

    public func send(_ type: MessageType, _ payload: Data = Data()) {
        guard !closed.hasFired else { return }
        stream.write(Framer.encode(type, payload))
    }

    /// Writes bytes outside the message framing (the Android resynchronization marker).
    public func sendRaw(_ data: Data) {
        guard !closed.hasFired else { return }
        stream.write(data)
    }

    public func sendJSON<T: Encodable>(_ type: MessageType, _ value: T) {
        send(type, JSONCoding.encode(value))
    }

    /// Closes the connection. Safe from any thread; the close callback runs on `queue`.
    public func close(error: Error? = nil) {
        if let error {
            queue.async { [self] in
                stream.close()
                handleClose(error)
            }
        } else {
            stream.close()
        }
    }
}
