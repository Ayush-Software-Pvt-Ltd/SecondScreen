import Foundation
import os

/// Logging to the unified log and to a rotating file in ~/Library/Logs/SecondScreen,
/// so a user can send a diagnostics file from a Mac that is not reachable over SSH.
public struct AppLog: Sendable {
    public static let subsystem = "app.secondscreen"

    public let category: String
    private let logger: Logger

    public init(_ category: String) {
        self.category = category
        self.logger = Logger(subsystem: AppLog.subsystem, category: category)
    }

    public func debug(_ message: @autoclosure () -> String) {
        guard FileLog.shared.verbose else { return }
        let text = message()
        logger.debug("\(text, privacy: .public)")
        FileLog.shared.write(level: "DEBUG", category: category, message: text)
    }

    public func info(_ message: @autoclosure () -> String) {
        let text = message()
        logger.info("\(text, privacy: .public)")
        FileLog.shared.write(level: "INFO", category: category, message: text)
    }

    public func warning(_ message: @autoclosure () -> String) {
        let text = message()
        logger.warning("\(text, privacy: .public)")
        FileLog.shared.write(level: "WARN", category: category, message: text)
    }

    public func error(_ message: @autoclosure () -> String) {
        let text = message()
        logger.error("\(text, privacy: .public)")
        FileLog.shared.write(level: "ERROR", category: category, message: text)
    }
}

public final class FileLog: @unchecked Sendable {
    public static let shared = FileLog()

    private let queue = DispatchQueue(label: "app.secondscreen.filelog", qos: .utility)
    private var handle: FileHandle?
    private var fileURL: URL?
    private var bytesWritten: UInt64 = 0
    private let maxBytes: UInt64 = 8 * 1024 * 1024
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private let verboseLock = NSLock()
    private var _verbose = false

    public var verbose: Bool {
        get { verboseLock.withLock { _verbose } }
        set { verboseLock.withLock { _verbose = newValue } }
    }

    public var currentFileURL: URL? { queue.sync { fileURL } }

    public func configure(directory: URL, fileName: String) {
        queue.sync {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(fileName)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            bytesWritten = (try? handle?.seekToEnd()) ?? 0
            fileURL = url
        }
    }

    func write(level: String, category: String, message: String) {
        let line = "\(formatter.string(from: Date())) [\(level)] \(category): \(message)\n"
        queue.async { [self] in
            guard handle != nil, let data = line.data(using: .utf8) else { return }
            if bytesWritten + UInt64(data.count) > maxBytes { rotate() }
            try? handle?.write(contentsOf: data)
            bytesWritten += UInt64(data.count)
        }
    }

    private func rotate() {
        guard let fileURL else { return }
        try? handle?.close()
        let old = fileURL.deletingPathExtension().appendingPathExtension("old.log")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: fileURL, to: old)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
        bytesWritten = 0
    }
}
