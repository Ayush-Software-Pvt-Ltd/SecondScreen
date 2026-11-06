import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import VideoToolbox

public struct DecodedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let frameId: UInt64
    public let captureTimeNanos: UInt64
    public let decodedAt: UInt64
    public let decodeDurationNanos: UInt64
}

public enum VideoDecoderError: Error, CustomStringConvertible {
    case missingParameterSets
    case formatDescription
    case sessionCreation(OSStatus)
    case decode(OSStatus)

    public var description: String {
        switch self {
        case .missingParameterSets: "Keyframe without parameter sets"
        case .formatDescription: "Invalid codec parameter sets"
        case .sessionCreation(let status): "Could not create the video decoder (\(status))"
        case .decode(let status): "Video decoding failed (\(status))"
        }
    }
}

/// Hardware HEVC/H.264 decoder producing IOSurface-backed, Metal-compatible 4:2:0 full-range pixel buffers.
/// Drive it from one serial queue.
public final class VideoDecoder: @unchecked Sendable {
    public let codec: VideoCodec
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var currentParameterSets: [Data] = []
    private var waitingForKeyframe = true
    private let onFrame: @Sendable (DecodedFrame) -> Void
    private let log = AppLog("Decoder")

    public init(codec: VideoCodec, onFrame: @escaping @Sendable (DecodedFrame) -> Void) {
        self.codec = codec
        self.onFrame = onFrame
    }

    deinit {
        invalidate()
    }

    public var needsKeyframe: Bool { waitingForKeyframe }

    public func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        currentParameterSets = []
        waitingForKeyframe = true
    }

    /// Decodes one frame. Throws when the receiver should ask for a keyframe.
    public func decode(_ packet: VideoFramePacket) throws {
        if packet.isKeyframe {
            guard !packet.parameterSets.isEmpty else { throw VideoDecoderError.missingParameterSets }
            if packet.parameterSets != currentParameterSets || session == nil {
                try rebuild(parameterSets: packet.parameterSets)
            }
            waitingForKeyframe = false
        } else if waitingForKeyframe {
            return // drop until the keyframe arrives (the keyframe request is already outstanding)
        }
        guard let session, let formatDescription else { throw VideoDecoderError.formatDescription }

        let sampleBuffer = try makeSampleBuffer(packet.nalUnits, format: formatDescription)
        let frameId = packet.frameId
        let capture = packet.captureTimeNanos
        let started = MonotonicClock.nanoseconds()
        let decodeError = StatusBox()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { [onFrame] status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else {
                decodeError.set(status == noErr ? kVTVideoDecoderBadDataErr : status)
                return
            }
            let now = MonotonicClock.nanoseconds()
            onFrame(DecodedFrame(pixelBuffer: imageBuffer, frameId: frameId, captureTimeNanos: capture, decodedAt: now, decodeDurationNanos: now - started))
        }
        let callbackStatus = decodeError.value
        if status != noErr || callbackStatus != noErr {
            waitingForKeyframe = true
            if status == kVTInvalidSessionErr {
                invalidate()
            }
            throw VideoDecoderError.decode(status != noErr ? status : callbackStatus)
        }
    }

    private func rebuild(parameterSets: [Data]) throws {
        guard let format = ParameterSets.makeFormatDescription(codec: codec, parameterSets: parameterSets) else {
            throw VideoDecoderError.formatDescription
        }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
            formatDescription = format
            currentParameterSets = parameterSets
            return
        }
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: format,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let created else { throw VideoDecoderError.sessionCreation(status) }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        formatDescription = format
        currentParameterSets = parameterSets
        var hardwareValue: Unmanaged<CFTypeRef>?
        _ = withUnsafeMutablePointer(to: &hardwareValue) { pointer in
            VTSessionCopyProperty(created, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: pointer)
        }
        let hardware = hardwareValue?.takeRetainedValue() as? Bool ?? false
        log.info("Decoder ready: \(codec.rawValue), hardware=\(hardware)")
    }

    private func makeSampleBuffer(_ data: Data, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        )
        guard status == kCMBlockBufferNoErr, let block else { throw VideoDecoderError.decode(status) }
        status = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard status == kCMBlockBufferNoErr else { throw VideoDecoderError.decode(status) }
        var sampleBuffer: CMSampleBuffer?
        var size = data.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { throw VideoDecoderError.decode(status) }
        return sampleBuffer
    }
}


/// Thread-safe holder for a status written from a VideoToolbox callback.
final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var status: OSStatus = noErr

    func set(_ value: OSStatus) { lock.withLock { status = value } }
    var value: OSStatus { lock.withLock { status } }
}
