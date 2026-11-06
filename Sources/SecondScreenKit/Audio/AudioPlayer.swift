import AVFoundation
import Foundation
import os

/// Plays the host's sound on this Mac (display role).
///
/// Packets go into a PlayoutBuffer; an AVAudioSourceNode pulls from it on the output device's real-time thread.
/// For automated tests, `--audio-dump <file.wav>` renders into a file at real-time pace instead of the speakers.
public final class AudioPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.secondscreen.audio-player", qos: .userInteractive)
    private let log = AppLog("Audio")
    private let dumpURL: URL?
    private let lock = OSAllocatedUnfairLock()
    // Lock-protected: the stream being played, read by the network side and the render thread.
    private var streamId: UInt32?
    private var buffer: PlayoutBuffer?

    // Queue-confined.
    private var engine: AVAudioEngine?
    private var configurationObserver: NSObjectProtocol?
    private var dumpTimer: DispatchSourceTimer?
    private var dumpFile: AVAudioFile?
    private var statsTimer: DispatchSourceTimer?

    private static let format = AVAudioFormat(standardFormatWithSampleRate: Double(AudioWireFormat.sampleRate), channels: AVAudioChannelCount(AudioWireFormat.channels))!

    public init(dumpPath: String? = LaunchOptions.current.audioDumpPath) {
        dumpURL = dumpPath.map { URL(fileURLWithPath: $0) }
    }

    public var isPlaying: Bool { lock.withLockUnchecked { buffer != nil } }

    /// Starts playing a stream. Repeating the current stream's start (the host does that after switching paths) keeps
    /// what is buffered.
    public func start(_ message: AudioStartMessage, targetSeconds: Double) {
        guard message.codec == AudioWireFormat.codec, message.sampleRate == AudioWireFormat.sampleRate, message.channels == AudioWireFormat.channels else {
            log.warning("Unsupported audio stream \(message.codec) \(message.sampleRate) Hz \(message.channels) ch")
            return
        }
        let isNew = lock.withLockUnchecked {
            guard streamId != message.streamId else { return false }
            streamId = message.streamId
            buffer = PlayoutBuffer(targetSeconds: targetSeconds)
            return true
        }
        guard isNew else { return }
        log.info("Playing sound from the host (stream \(message.streamId), \(Int(targetSeconds * 1000)) ms buffer)")
        queue.async { [self] in startOutput() }
    }

    public func push(_ packet: AudioFramePacket) {
        let target = lock.withLockUnchecked { streamId == packet.streamId ? buffer : nil }
        target?.push(pcm: packet.pcm)
    }

    public func stop() {
        let wasPlaying = lock.withLockUnchecked {
            defer { streamId = nil; buffer = nil }
            return buffer != nil
        }
        guard wasPlaying else { return }
        log.info("Sound stopped")
        queue.async { [self] in stopOutput() }
    }

    // MARK: - Output (queue)

    private func startOutput() {
        guard engine == nil else { return }
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: Self.format) { [weak self] isSilence, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let self, let buffer = self.lock.withLockUnchecked({ self.buffer }) else {
                for channel in buffers { if let data = channel.mData { memset(data, 0, Int(channel.mDataByteSize)) } }
                isSilence.pointee = true
                return noErr
            }
            buffer.pull(into: buffers, frames: Int(frameCount))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: Self.format)
        do {
            if let dumpURL {
                try engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 4096)
                dumpFile = try AVAudioFile(forWriting: dumpURL, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: AudioWireFormat.sampleRate,
                    AVNumberOfChannelsKey: AudioWireFormat.channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                ], commonFormat: .pcmFormatFloat32, interleaved: false)
            }
            try engine.start()
        } catch {
            log.error("Could not start sound output: \(error)")
            return
        }
        self.engine = engine
        if dumpURL != nil {
            startDumpClock(engine)
        } else {
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    // The output device changed (headphones, AirPlay, ...): restart on the new one.
                    self.log.info("Sound output changed; restarting")
                    self.stopOutput()
                    if self.isPlaying { self.startOutput() }
                }
            }
        }
        startStatsTimer()
    }

    private func stopOutput() {
        dumpTimer?.cancel()
        dumpTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine?.stop()
        engine = nil
        dumpFile = nil
    }

    /// Test sink: pull audio at real-time pace, like an output device would, and append it to the dump file.
    private func startDumpClock(_ engine: AVAudioEngine) {
        guard let renderBuffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 4096) else { return }
        let started = MonotonicClock.nanoseconds()
        var rendered: UInt64 = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, let file = self.dumpFile else { return }
            let due = (MonotonicClock.nanoseconds() - started) * UInt64(AudioWireFormat.sampleRate) / 1_000_000_000
            while rendered < due {
                let count = AVAudioFrameCount(min(due - rendered, 4096))
                guard (try? engine.renderOffline(count, to: renderBuffer)) == .success else { return }
                try? file.write(from: renderBuffer)
                rendered += UInt64(renderBuffer.frameLength)
            }
        }
        timer.resume()
        dumpTimer = timer
    }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, let stats = self.lock.withLockUnchecked({ self.buffer?.stats }) else { return }
            self.log.debug(String(format: "sound: queued %.0f ms, target %.0f ms, underruns %d, dropped %d",
                                  stats.queuedSeconds * 1000, stats.targetSeconds * 1000, stats.underruns, stats.dropped))
        }
        timer.resume()
        statsTimer = timer
    }
}
