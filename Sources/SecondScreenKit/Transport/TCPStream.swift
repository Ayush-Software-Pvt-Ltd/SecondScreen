import Foundation
import Network

/// A TCP connection (Network.framework) exposed as a ByteStream.
public final class TCPStream: ByteStream, @unchecked Sendable {
    private let connection: NWConnection
    private let closedFlag = OnceFlag()
    private let lock = NSLock()
    private var handler: ByteStreamHandler?
    private var queue: DispatchQueue?
    private var pending = 0
    private var currentLinkKind: LinkKind
    private var connectTimer: DispatchSourceTimer?
    private let log = AppLog("TCP")

    public var linkKind: LinkKind { lock.withLock { currentLinkKind } }
    public var pendingWriteBytes: Int { lock.withLock { pending } }
    public let remoteDescription: String

    /// Wraps an accepted (server-side) connection.
    public init(accepted connection: NWConnection) {
        self.connection = connection
        self.remoteDescription = "\(connection.endpoint)"
        self.currentLinkKind = .other
    }

    /// Creates an outgoing connection, optionally pinned to one network interface.
    public init(endpoint: NWEndpoint, interface: NWInterface?) {
        let parameters = TCPStream.makeParameters()
        if let interface {
            parameters.requiredInterface = interface
        }
        self.connection = NWConnection(to: endpoint, using: parameters)
        self.remoteDescription = interface.map { "\(endpoint) via \($0.name)" } ?? "\(endpoint)"
        self.currentLinkKind = LinkKind.classify(interface)
    }

    public static func makeParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 6
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        parameters.includePeerToPeer = false
        return parameters
    }

    public func start(queue: DispatchQueue, handler: ByteStreamHandler) {
        lock.withLock {
            self.handler = handler
            self.queue = queue
        }
        connection.stateUpdateHandler = { [weak self] state in
            self?.handleState(state)
        }
        // Network.framework keeps retrying in .waiting forever; give up after a while so discovery can try other paths.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 8)
        timer.setEventHandler { [weak self] in
            guard let self, self.connection.state != .ready else { return }
            self.finish(StreamError.timedOut("connecting to \(self.remoteDescription)"))
        }
        timer.resume()
        lock.withLock { connectTimer = timer }
        connection.start(queue: queue)
    }

    private func handleState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lock.withLock {
                connectTimer?.cancel()
                connectTimer = nil
                if let path = connection.currentPath {
                    let interface = path.availableInterfaces.first { path.usesInterfaceType($0.type) } ?? path.availableInterfaces.first
                    let kind = LinkKind.classify(interface)
                    if kind != .other || currentLinkKind == .other {
                        currentLinkKind = kind
                    }
                }
            }
            lock.withLock { handler }?.onReady()
            receive()
        case .failed(let error):
            finish(error)
        case .cancelled:
            finish(nil)
        case .waiting(let error):
            log.debug("Waiting (\(remoteDescription)): \(error)")
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                self.lock.withLock { self.handler }?.onData(content)
            }
            if let error {
                self.finish(error)
            } else if isComplete {
                self.finish(nil)
            } else if !self.closedFlag.hasFired {
                self.receive()
            }
        }
    }

    public func write(_ data: Data) {
        guard !closedFlag.hasFired, !data.isEmpty else { return }
        let count = data.count
        lock.withLock { pending += count }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.lock.withLock { self.pending -= count }
            if let error {
                self.finish(error)
            }
        })
    }

    public func close() {
        finish(nil)
    }

    private func finish(_ error: Error?) {
        guard closedFlag.fire() else { return }
        let (handler, timer, queue) = lock.withLock { () -> (ByteStreamHandler?, DispatchSourceTimer?, DispatchQueue?) in
            let result = (self.handler, connectTimer, self.queue)
            self.handler = nil
            connectTimer = nil
            return result
        }
        timer?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        // Always notify asynchronously on the stream queue, whichever thread closed the stream.
        if let handler, let queue {
            queue.async { handler.onClose(error) }
        }
    }
}
