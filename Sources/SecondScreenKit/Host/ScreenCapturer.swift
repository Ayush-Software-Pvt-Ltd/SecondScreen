import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

public struct CapturedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let captureTimeNanos: UInt64
}

public enum ScreenCaptureError: Error, CustomStringConvertible {
    case permissionDenied
    /// The user clicked Stop in macOS's screen-recording indicator in the menu bar.
    case stoppedByUser
    case displayNotFound
    case failed(String)

    public var description: String {
        switch self {
        case .permissionDenied: "SecondScreen needs Screen Recording permission to show your screen on the other device."
        case .stoppedByUser: "Sharing was stopped from the menu bar."
        case .displayNotFound: "The virtual display is not available for capture."
        case .failed(let reason): "Screen capture failed: \(reason)"
        }
    }
}

/// Captures one display with ScreenCaptureKit, scaled to the stream size, as full-range 4:2:0 YCbCr.
/// ScreenCaptureKit only delivers a frame when something on the display changed.
public final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public struct Settings: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public var fps: Int
        public var colorSpace: StreamColorSpace
    }

    public let displayID: CGDirectDisplayID
    private let outputQueue = DispatchQueue(label: "app.secondscreen.capture", qos: .userInteractive)
    private let onFrame: @Sendable (CapturedFrame) -> Void
    private let onStop: @Sendable (Error) -> Void
    private var stream: SCStream?
    private var settings: Settings
    private let log = AppLog("Capture")

    public init(displayID: CGDirectDisplayID, settings: Settings, onFrame: @escaping @Sendable (CapturedFrame) -> Void, onStop: @escaping @Sendable (Error) -> Void) {
        self.displayID = displayID
        self.settings = settings
        self.onFrame = onFrame
        self.onStop = onStop
    }

    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    public func start() async throws {
        guard Self.hasPermission else { throw ScreenCaptureError.permissionDenied }
        let display = try await findDisplay()
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: makeConfiguration(settings), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
        do {
            try await stream.startCapture()
        } catch {
            throw Self.mapError(error)
        }
        self.stream = stream
        log.info("Capturing display \(displayID) at \(settings.width)x\(settings.height)@\(settings.fps)")
    }

    public func update(_ newSettings: Settings) async throws {
        settings = newSettings
        guard let stream else { return }
        try await stream.updateConfiguration(makeConfiguration(newSettings))
        log.info("Capture reconfigured to \(newSettings.width)x\(newSettings.height)")
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    private func findDisplay() async throws -> SCDisplay {
        // A freshly created virtual display can take a moment to appear in the shareable content list.
        for attempt in 0..<30 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let display = content.displays.first(where: { $0.displayID == displayID }) {
                    return display
                }
            } catch {
                let mapped = Self.mapError(error)
                if case .permissionDenied = mapped { throw mapped }
                if attempt == 29 { throw mapped }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw ScreenCaptureError.displayNotFound
    }

    private func makeConfiguration(_ settings: Settings) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = settings.width
        configuration.height = settings.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        configuration.colorSpaceName = settings.colorSpace.cgColorSpaceName
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.showsCursor = true
        configuration.queueDepth = 6
        configuration.scalesToFit = true
        configuration.backgroundColor = .black
        configuration.capturesAudio = false
        configuration.preservesAspectRatio = false
        configuration.captureResolution = .best
        return configuration
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else {
            return
        }
        onFrame(CapturedFrame(pixelBuffer: pixelBuffer, captureTimeNanos: MonotonicClock.nanoseconds()))
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let mapped = Self.mapError(error)
        if case .stoppedByUser = mapped {
            log.info("The user stopped sharing from the menu bar")
        } else {
            log.error("Capture stopped: \(error.localizedDescription)")
        }
        self.stream = nil
        onStop(mapped)
    }

    static func mapError(_ error: Error) -> ScreenCaptureError {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain {
            switch nsError.code {
            case SCStreamError.userDeclined.rawValue: return .permissionDenied
            case SCStreamError.userStopped.rawValue: return .stoppedByUser
            default: break
            }
        }
        return .failed(nsError.localizedDescription)
    }
}
