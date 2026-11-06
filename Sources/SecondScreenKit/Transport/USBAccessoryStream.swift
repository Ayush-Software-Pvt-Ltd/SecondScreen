@preconcurrency import CUSBAccessory
import Foundation

/// An Android Open Accessory bulk pipe pair exposed as a ByteStream.
/// Reads happen on a dedicated thread; writes on a serial queue (USB bulk transfers block).
public final class USBAccessoryStream: ByteStream, @unchecked Sendable {
    private let pipe: SSUSBAccessoryPipe
    private let writeQueue = DispatchQueue(label: "app.secondscreen.usb.write", qos: .userInteractive)
    private let closedFlag = OnceFlag()
    private let lock = NSLock()
    private var handler: ByteStreamHandler?
    private var queue: DispatchQueue?
    private var pending = 0

    /// Called once (on an arbitrary thread) after the stream closed for any reason.
    public var onFinished: (@Sendable () -> Void)?

    public let linkKind: LinkKind = .usb
    public let remoteDescription: String
    public var pendingWriteBytes: Int { lock.withLock { pending } }

    public init(pipe: SSUSBAccessoryPipe, description: String) {
        self.pipe = pipe
        self.remoteDescription = description
    }

    public func start(queue: DispatchQueue, handler: ByteStreamHandler) {
        lock.withLock {
            self.queue = queue
            self.handler = handler
        }
        let thread = Thread { [self] in readLoop() }
        thread.name = "SecondScreen USB reader"
        thread.qualityOfService = .userInteractive
        thread.start()
        queue.async { handler.onReady() }
    }

    private func readLoop() {
        let capacity = 16 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        while !closedFlag.hasFired {
            let count = pipe.read(into: buffer, maxLength: UInt(capacity))
            if count < 0 {
                finish(StreamError.closed)
                return
            }
            if count == 0 { continue }
            let data = Data(bytes: buffer, count: count)
            let (handler, queue) = lock.withLock { (self.handler, self.queue) }
            if let handler, let queue {
                queue.async { handler.onData(data) }
            }
        }
    }

    public func write(_ data: Data) {
        guard !closedFlag.hasFired, !data.isEmpty else { return }
        let count = data.count
        lock.withLock { pending += count }
        writeQueue.async { [self] in
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                return pipe.write(base, length: UInt(raw.count))
            }
            lock.withLock { pending -= count }
            if !ok { finish(StreamError.closed) }
        }
    }

    public func close() {
        finish(nil)
    }

    private func finish(_ error: Error?) {
        guard closedFlag.fire() else { return }
        pipe.close()
        onFinished?()
        let (handler, queue) = lock.withLock { () -> (ByteStreamHandler?, DispatchQueue?) in
            let result = (self.handler, self.queue)
            self.handler = nil
            return result
        }
        if let handler, let queue {
            queue.async { handler.onClose(error) }
        }
    }
}

// The ObjC objects are used from one queue at a time (device) or are internally synchronized (pipe).
extension SSUSBDevice: @retroactive @unchecked Sendable {}
extension SSUSBAccessoryPipe: @retroactive @unchecked Sendable {}
