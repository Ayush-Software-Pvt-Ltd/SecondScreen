import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import VideoToolbox

/// RGB space of a stream. Both use the sRGB transfer curve and BT.709 YCbCr matrix, full range.
public enum StreamColorSpace: String, Sendable {
    case displayP3
    case sRGB

    var primaries: CFString {
        self == .displayP3 ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2
    }

    public var cgColorSpaceName: CFString {
        self == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
    }
}

public struct EncodedFrame: Sendable {
    public let frameId: UInt64
    public let captureTimeNanos: UInt64
    public let isKeyframe: Bool
    public let parameterSets: [Data]
    /// NAL units with 4-byte big-endian length prefixes.
    public let nalUnits: Data
    public let encodeDurationNanos: UInt64
}

public enum VideoEncoderError: Error, CustomStringConvertible {
    case sessionCreation(OSStatus)
    case encode(OSStatus)

    public var description: String {
        switch self {
        case .sessionCreation(let status): "Could not create the hardware video encoder (\(status))"
        case .encode(let status): "Video encoding failed (\(status))"
        }
    }
}

/// Hardware HEVC/H.264 encoder tuned for low-latency screen content.
public final class VideoEncoder: @unchecked Sendable {
    public struct Configuration: Equatable, Sendable {
        public var codec: VideoCodec
        public var width: Int
        public var height: Int
        public var fps: Int
        public var bitrate: Int
        public var colorSpace: StreamColorSpace

        public init(codec: VideoCodec, width: Int, height: Int, fps: Int, bitrate: Int, colorSpace: StreamColorSpace) {
            self.codec = codec
            self.width = width
            self.height = height
            self.fps = fps
            self.bitrate = bitrate
            self.colorSpace = colorSpace
        }
    }

    public let configuration: Configuration
    private let session: VTCompressionSession
    private let log = AppLog("Encoder")
    private let onFrame: @Sendable (EncodedFrame) -> Void
    private let onError: @Sendable (Error) -> Void
    private let lock = NSLock()
    private var invalidated = false
    private var lastPTS: Int64 = 0

    public init(configuration: Configuration, onFrame: @escaping @Sendable (EncodedFrame) -> Void, onError: @escaping @Sendable (Error) -> Void) throws {
        self.configuration = configuration
        self.onFrame = onFrame
        self.onError = onError

        let codecType = configuration.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        // Regular rate control in real-time mode with speed prioritized: measured on M3 Max at about 11 ms per
        // 2880x1800 frame, versus 16-37 ms with kVTVideoEncoderSpecification_EnableLowLatencyRateControl.
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(configuration.width),
            height: Int32(configuration.height),
            codecType: codecType,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else { throw VideoEncoderError.sessionCreation(status) }
        session = created

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, configuration.codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.fps as CFNumber)
        applyBitrate(configuration.bitrate)
        // Keyframes only when a receiver asks for one; periodic keyframes cause latency spikes.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (configuration.fps * 3600) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3600 as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, configuration.colorSpace.primaries)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit {
        invalidate()
    }

    private func set(_ key: CFString, _ value: CFTypeRef, quiet: Bool = false) {
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr, !quiet {
            log.debug("Encoder property \(key) not applied (\(status))")
        }
    }

    public func setBitrate(_ bitrate: Int) {
        applyBitrate(bitrate)
    }

    /// Average bitrate plus a hard ceiling over a quarter second, so a burst of motion cannot flood the link.
    private func applyBitrate(_ bitrate: Int) {
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        let bytesPerQuarterSecond = Double(bitrate) / 8 * 0.25 * 1.5
        set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerQuarterSecond as CFNumber, 0.25 as CFNumber] as CFArray)
    }

    public func encode(_ pixelBuffer: CVPixelBuffer, frameId: UInt64, captureTimeNanos: UInt64, forceKeyframe: Bool) {
        let pts: Int64 = lock.withLock {
            // Presentation timestamps must strictly increase, even when the same capture is encoded again.
            let micros = Int64(MonotonicClock.nanoseconds() / 1000)
            lastPTS = max(micros, lastPTS + 1)
            return invalidated ? -1 : lastPTS
        }
        guard pts >= 0 else { return }
        // ScreenCaptureKit tags its buffers BT.709 primaries and transfer even though the pixels use the requested RGB
        // space with the sRGB curve. Describe them correctly; that also matches the session's color properties, so
        // VideoToolbox does not insert a (lossy, slower) color conversion before encoding.
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, configuration.colorSpace.primaries, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        let properties: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let started = MonotonicClock.nanoseconds()
        let codec = configuration.codec
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [onFrame, onError] status, _, sampleBuffer in
            guard status == noErr else {
                onError(VideoEncoderError.encode(status))
                return
            }
            // A nil sample buffer means the encoder dropped the frame.
            guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else { return }
            do {
                let frame = try VideoEncoder.makeFrame(
                    sampleBuffer,
                    codec: codec,
                    frameId: frameId,
                    captureTimeNanos: captureTimeNanos,
                    encodeDuration: MonotonicClock.nanoseconds() - started
                )
                onFrame(frame)
            } catch {
                onError(error)
            }
        }
        if status != noErr {
            onError(VideoEncoderError.encode(status))
        }
    }

    public func invalidate() {
        let shouldInvalidate = lock.withLock { () -> Bool in
            defer { invalidated = true }
            return !invalidated
        }
        if shouldInvalidate {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
    }

    static func makeFrame(_ sampleBuffer: CMSampleBuffer, codec: VideoCodec, frameId: UInt64, captureTimeNanos: UInt64, encodeDuration: UInt64) throws -> EncodedFrame {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        var parameterSets: [Data] = []
        var nalHeaderLength: Int32 = 4
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            (parameterSets, nalHeaderLength) = ParameterSets.extract(from: format, codec: codec)
            if !isKeyframe { parameterSets = [] }
        }

        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw WireError.malformed("encoded sample without data")
        }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw WireError.malformed("encoded sample copy (\(status))") }
        if nalHeaderLength != 4 {
            data = try ParameterSets.normalizeLengthPrefixes(data, from: Int(nalHeaderLength))
        }
        return EncodedFrame(
            frameId: frameId,
            captureTimeNanos: captureTimeNanos,
            isKeyframe: isKeyframe,
            parameterSets: parameterSets,
            nalUnits: data,
            encodeDurationNanos: encodeDuration
        )
    }
}

public enum ParameterSets {
    /// Returns the codec parameter sets (VPS/SPS/PPS or SPS/PPS) and the NAL length header size.
    public static func extract(from format: CMFormatDescription, codec: VideoCodec) -> ([Data], Int32) {
        var count = 0
        var headerLength: Int32 = 4
        let first: OSStatus
        switch codec {
        case .hevc:
            first = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
        case .h264:
            first = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &headerLength)
        }
        guard first == noErr else { return ([], headerLength) }
        var sets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            switch codec {
            case .hevc:
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            case .h264:
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            if status == noErr, let pointer, size > 0 {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return (sets, headerLength)
    }

    /// Rewrites 1/2-byte NAL length prefixes as 4-byte prefixes.
    static func normalizeLengthPrefixes(_ data: Data, from size: Int) throws -> Data {
        var output = Data(capacity: data.count + 64)
        var offset = data.startIndex
        while offset < data.endIndex {
            guard offset + size <= data.endIndex else { throw WireError.truncated("NAL prefix") }
            var length = 0
            for index in 0..<size { length = length << 8 | Int(data[offset + index]) }
            offset += size
            guard offset + length <= data.endIndex else { throw WireError.truncated("NAL unit") }
            withUnsafeBytes(of: UInt32(length).bigEndian) { output.append(contentsOf: $0) }
            output.append(data[offset..<(offset + length)])
            offset += length
        }
        return output
    }

    /// Builds a format description from received parameter sets (4-byte NAL length prefixes).
    public static func makeFormatDescription(codec: VideoCodec, parameterSets: [Data]) -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty else { return nil }
        let buffers: [UnsafeMutablePointer<UInt8>] = parameterSets.map { set in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = parameterSets.map(\.count)
        var description: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeBufferPointer { pointerBuffer in
            sizes.withUnsafeBufferPointer { sizeBuffer in
                switch codec {
                case .hevc:
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &description
                    )
                case .h264:
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: pointerBuffer.baseAddress!,
                        parameterSetSizes: sizeBuffer.baseAddress!,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description
                    )
                }
            }
        }
        return status == noErr ? description : nil
    }
}
