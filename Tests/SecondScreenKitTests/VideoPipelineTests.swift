import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import SecondScreenKit

/// Exercises the real hardware encoder and decoder. These run on the developer's Mac (Apple silicon or Intel).
@Suite(.serialized)
struct VideoPipelineTests {
    final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var frames: [EncodedFrame] = []
        var latencies: [Double] = []
        var submitted: [UInt64: UInt64] = [:]
        var errors: [Error] = []
    }

    static func makeFrame(width: Int, height: Int, seed: Int, pool: CVPixelBufferPool) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        let pixelBuffer = buffer!
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        let luma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        for y in 0..<height {
            let row = luma + y * lumaStride
            for x in 0..<width {
                // Text-like high-frequency pattern plus a moving bar.
                let bar = (x / 64 + seed) % 16 == 0
                row[x] = bar ? 30 : UInt8(truncatingIfNeeded: ((x ^ y) & 8) == 0 ? 235 : 40)
            }
        }
        let chroma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)!.assumingMemoryBound(to: UInt8.self)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        for y in 0..<(height / 2) {
            memset(chroma + y * chromaStride, 128, width)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }

    static func makePool(width: Int, height: Int) -> CVPixelBufferPool {
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ] as CFDictionary, &pool)
        return pool!
    }

    @Test(arguments: [(2880, 1800), (3000, 1920), (3456, 2234)])
    func encoderLatencyAndRoundTrip(width: Int, height: Int) async throws {
        let collector = Collector()
        let encoder = try VideoEncoder(
            configuration: .init(codec: .hevc, width: width, height: height, fps: 60, bitrate: 92_000_000, colorSpace: .displayP3),
            onFrame: { frame in
                collector.lock.withLock {
                    collector.frames.append(frame)
                    if let start = collector.submitted[frame.frameId] {
                        collector.latencies.append(Double(MonotonicClock.nanoseconds() - start) / 1e6)
                    }
                }
            },
            onError: { error in collector.lock.withLock { collector.errors.append(error) } }
        )
        let pool = Self.makePool(width: width, height: height)
        let buffers = (0..<8).map { Self.makeFrame(width: width, height: height, seed: $0, pool: pool) }
        for index in 0..<60 {
            let frameId = UInt64(index + 1)
            collector.lock.withLock { collector.submitted[frameId] = MonotonicClock.nanoseconds() }
            encoder.encode(buffers[index % buffers.count], frameId: frameId, captureTimeNanos: MonotonicClock.nanoseconds(), forceKeyframe: index == 0)
            try await Task.sleep(nanoseconds: 16_666_667)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        encoder.invalidate()

        let (frames, latencies, errors) = collector.lock.withLock { (collector.frames, collector.latencies, collector.errors) }
        #expect(errors.isEmpty, "encoder errors: \(errors)")
        #expect(frames.count == 60)
        #expect(frames.first?.isKeyframe == true)
        #expect(frames.first?.parameterSets.count ?? 0 >= 3, "HEVC keyframe must carry VPS/SPS/PPS")
        let sorted = latencies.dropFirst(5).sorted()
        let median = sorted[sorted.count / 2]
        print("Encoder \(width)x\(height): median latency \(String(format: "%.1f", median)) ms")
        #expect(median < 25, "hardware encode latency regressed: \(median) ms")

        // Decode everything back and check the frames arrive in order with the right size.
        let decodedCount = Collector()
        let decoder = VideoDecoder(codec: .hevc) { frame in
            decodedCount.lock.withLock {
                decodedCount.frames.append(EncodedFrame(frameId: frame.frameId, captureTimeNanos: 0, isKeyframe: false, parameterSets: [], nalUnits: Data(), encodeDurationNanos: 0))
                #expect(CVPixelBufferGetWidth(frame.pixelBuffer) == width)
                #expect(CVPixelBufferGetHeight(frame.pixelBuffer) == height)
            }
        }
        for frame in frames {
            let packet = VideoFramePacket(streamId: 1, frameId: frame.frameId, captureTimeNanos: frame.captureTimeNanos, isKeyframe: frame.isKeyframe, parameterSets: frame.parameterSets, nalUnits: frame.nalUnits)
            try decoder.decode(try VideoFramePacket.parse(packet.serialized()))
        }
        decoder.invalidate()
        let decoded = decodedCount.lock.withLock { decodedCount.frames.map(\.frameId) }
        #expect(decoded == frames.map(\.frameId))
    }
}

/// Screen content must survive the codec pixel-exactly: 1-pixel stripes keep their phase at every x position,
/// also for widths that are not a multiple of 16 (the Magic Pad 2 is 3000 pixels wide).
@Suite(.serialized)
struct PixelExactnessTests {
    @Test(arguments: [(3000, 1920), (2880, 1800)])
    func stripesKeepTheirPhase(width: Int, height: Int) async throws {
        let pool = VideoPipelineTests.makePool(width: width, height: height)
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        let frame = try #require(created)
        CVPixelBufferLockBaseAddress(frame, [])
        let luma = CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        for y in 0..<height { for x in 0..<width { luma[y * lumaStride + x] = x % 2 == 0 ? 0 : 255 } }
        let chroma = CVPixelBufferGetBaseAddressOfPlane(frame, 1)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<(height / 2) { memset(chroma + y * CVPixelBufferGetBytesPerRowOfPlane(frame, 1), 128, width) }
        CVPixelBufferUnlockBaseAddress(frame, [])

        let collector = VideoPipelineTests.Collector()
        let encoder = try VideoEncoder(
            configuration: .init(codec: .hevc, width: width, height: height, fps: 60, bitrate: 80_000_000, colorSpace: .sRGB),
            onFrame: { encoded in collector.lock.withLock { collector.frames.append(encoded) } },
            onError: { error in collector.lock.withLock { collector.errors.append(error) } }
        )
        for index in 0..<6 {
            encoder.encode(frame, frameId: UInt64(index + 1), captureTimeNanos: 0, forceKeyframe: index == 0)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        encoder.invalidate()
        let frames = collector.lock.withLock { collector.frames }
        #expect(frames.count == 6)

        final class Output: @unchecked Sendable { var buffer: CVPixelBuffer? }
        let output = Output()
        let decoder = VideoDecoder(codec: .hevc) { decoded in output.buffer = decoded.pixelBuffer }
        for encoded in frames {
            try decoder.decode(VideoFramePacket(streamId: 1, frameId: encoded.frameId, captureTimeNanos: 0, isKeyframe: encoded.isKeyframe, parameterSets: encoded.parameterSets, nalUnits: encoded.nalUnits))
        }
        decoder.invalidate()
        let decoded = try #require(output.buffer)
        #expect(CVPixelBufferGetWidth(decoded) == width)
        CVPixelBufferLockBaseAddress(decoded, .readOnly)
        let decodedLuma = CVPixelBufferGetBaseAddressOfPlane(decoded, 0)!.assumingMemoryBound(to: UInt8.self)
        let decodedStride = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        var wrongPhase = 0
        let row = height / 2
        for x in 0..<width {
            let value = Int(decodedLuma[row * decodedStride + x])
            let expectedDark = x % 2 == 0
            if expectedDark ? value > 96 : value < 160 { wrongPhase += 1 }
        }
        CVPixelBufferUnlockBaseAddress(decoded, .readOnly)
        #expect(wrongPhase == 0, "\(wrongPhase) of \(width) pixels lost their stripe phase")
    }
}

struct ScreenCaptureErrorTests {
    /// Stop in macOS's screen-recording indicator must end sharing, not trigger a capture retry.
    @Test func menuBarStopIsRecognized() {
        let stopped = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userStopped.rawValue)
        guard case .stoppedByUser = ScreenCapturer.mapError(stopped) else {
            Issue.record("userStopped was not mapped to stoppedByUser")
            return
        }
        let declined = NSError(domain: SCStreamErrorDomain, code: SCStreamError.userDeclined.rawValue)
        guard case .permissionDenied = ScreenCapturer.mapError(declined) else {
            Issue.record("userDeclined was not mapped to permissionDenied")
            return
        }
        guard case .failed = ScreenCapturer.mapError(NSError(domain: SCStreamErrorDomain, code: SCStreamError.internalError.rawValue)) else {
            Issue.record("other errors must stay retryable failures")
            return
        }
    }
}
