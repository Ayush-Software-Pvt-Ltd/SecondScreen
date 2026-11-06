import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

/// A chunk of captured system audio in the wire format (48 kHz stereo, interleaved 16-bit little endian).
public struct CapturedAudio: Sendable {
    public let pcm: Data
    public let captureTimeNanos: UInt64
}

public enum AudioCaptureError: Error, CustomStringConvertible {
    case unsupported
    case coreAudio(String, OSStatus)
    case format(String)

    public var description: String {
        switch self {
        case .unsupported: "Playing sound on a second screen needs macOS 14.2 or later."
        case .coreAudio(let what, let status): "Could not \(what) (Core Audio error \(status))."
        case .format(let what): "Unsupported audio format: \(what)"
        }
    }
}

/// Captures what this Mac plays (every app except SecondScreen) and silences it on the Mac's own speakers while
/// capturing, so the sound moves to the second screen instead of playing twice.
///
/// Uses a Core Audio process tap (macOS 14.2+) with "muted when tapped": macOS mutes the tapped audio locally only
/// while the tap is being read, so the Mac's speakers come back by themselves when capture stops or this process exits.
public final class SystemAudioCapture: @unchecked Sendable {
    public static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    private let queue = DispatchQueue(label: "app.secondscreen.audio-capture", qos: .userInteractive)
    private let log = AppLog("AudioCapture")
    private let onAudio: @Sendable (CapturedAudio) -> Void
    private let onFailure: @Sendable (Error) -> Void
    /// Development: capture (and mute) only this process instead of the whole system.
    private let onlyProcess: pid_t?

    // Queue-confined state.
    private var running = false
    private var generation = 0
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var outputListener: AudioObjectPropertyListenerBlock?

    private static let wireFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioWireFormat.sampleRate), channels: AVAudioChannelCount(AudioWireFormat.channels), interleaved: true)!

    public init(onlyProcess: pid_t? = nil, onAudio: @escaping @Sendable (CapturedAudio) -> Void, onFailure: @escaping @Sendable (Error) -> Void) {
        self.onlyProcess = onlyProcess
        self.onAudio = onAudio
        self.onFailure = onFailure
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            do {
                try open()
                watchDefaultOutput()
            } catch {
                log.error("\(error)")
                close()
                running = false
                onFailure(error)
            }
        }
    }

    public func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            unwatchDefaultOutput()
            close()
            log.info("Capture stopped; this Mac plays its own sound again")
        }
    }

    // MARK: - Tap and aggregate device

    private func open() throws {
        guard #available(macOS 14.2, *) else { throw AudioCaptureError.unsupported }
        generation += 1

        let description: CATapDescription
        if let pid = onlyProcess {
            guard let process = Self.processObject(for: pid) else {
                throw AudioCaptureError.format("process \(pid) is not playing audio")
            }
            description = CATapDescription(stereoMixdownOfProcesses: [process])
        } else {
            let ourselves = Self.processObject(for: getpid()).map { [$0] } ?? []
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: ourselves)
        }
        description.uuid = UUID()
        description.name = "SecondScreen"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the audio tap")
        tapID = tap

        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &streamDescription), "read the tap format")
        guard let format = AVAudioFormat(streamDescription: &streamDescription), format.channelCount > 0 else {
            throw AudioCaptureError.format("tap format \(streamDescription)")
        }
        tapFormat = format
        guard let converter = AVAudioConverter(from: format, to: Self.wireFormat) else {
            throw AudioCaptureError.format("cannot convert \(format) to the wire format")
        }
        self.converter = converter

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SecondScreen Sound",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "create the capture device")
        aggregateID = device

        let currentGeneration = generation
        let tapBuffers = format.isInterleaved ? 1 : Int(format.channelCount)
        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [weak self] _, input, inputTime, _, _ in
            self?.received(input, time: inputTime.pointee, tapBuffers: tapBuffers, format: format, generation: currentGeneration)
        }, "start reading audio")
        ioProcID = procID
        try check(AudioDeviceStart(aggregateID, procID), "start the capture device")
        log.info("Capturing \(onlyProcess.map { "process \($0)" } ?? "system audio") at \(Int(format.sampleRate)) Hz, \(format.channelCount) ch; this Mac's speakers are muted while capturing")
    }

    private func close() {
        generation += 1
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        converter = nil
        tapFormat = nil
    }

    /// Real-time I/O thread: copy the tap's buffers (the last ones in the list, after any inputs of the clock device)
    /// and convert them off this thread.
    private func received(_ input: UnsafePointer<AudioBufferList>, time: AudioTimeStamp, tapBuffers: Int, format: AVAudioFormat, generation: Int) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count >= tapBuffers, let first = list.first else { return }
        let source = Array(list.suffix(tapBuffers))
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frames = Int(source[0].mDataByteSize) / bytesPerFrame
        guard frames > 0, first.mData != nil, let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        copy.frameLength = AVAudioFrameCount(frames)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (index, buffer) in source.enumerated() where index < destination.count {
            guard let from = buffer.mData, let to = destination[index].mData else { continue }
            memcpy(to, from, min(Int(buffer.mDataByteSize), Int(destination[index].mDataByteSize)))
        }
        let captureTime = time.mFlags.contains(.hostTimeValid) ? AudioConvertHostTimeToNanos(time.mHostTime) : MonotonicClock.nanoseconds()
        let handOff = BufferHandOff(buffer: copy)
        queue.async { [weak self] in
            self?.convert(handOff.buffer, captureTime: captureTime, generation: generation)
        }
    }

    /// Moves a freshly copied buffer from the I/O thread to the capture queue; nothing else references it.
    private struct BufferHandOff: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private func convert(_ buffer: AVAudioPCMBuffer, captureTime: UInt64, generation: Int) {
        guard generation == self.generation, let converter else { return }
        let ratio = Self.wireFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.wireFormat, frameCapacity: capacity) else { return }
        // The converter calls the input block synchronously, on this queue.
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = buffer
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let next = pending else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            pending = nil
            inputStatus.pointee = .haveData
            return next
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else {
            if let error { log.warning("Audio conversion failed: \(error)") }
            return
        }
        // Apple silicon and Intel are little endian, like the wire format.
        let pcm = Data(bytes: samples[0], count: Int(output.frameLength) * AudioWireFormat.bytesPerFrame)
        onAudio(CapturedAudio(pcm: pcm, captureTimeNanos: captureTime))
    }

    // MARK: - Output device changes

    /// The aggregate device is clocked by the output device; rebuild it when the user picks another output.
    private func watchDefaultOutput() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.queue.async {
                guard self.running else { return }
                self.log.info("Output device changed; restarting capture")
                self.close()
                do {
                    try self.open()
                } catch {
                    self.log.error("\(error)")
                    self.running = false
                    self.unwatchDefaultOutput()
                    self.onFailure(error)
                }
            }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr {
            outputListener = listener
        }
    }

    private func unwatchDefaultOutput() {
        guard let listener = outputListener else { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        outputListener = nil
    }

    // MARK: - Helpers

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw AudioCaptureError.coreAudio(what, status) }
    }

    private static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func defaultOutputDeviceUID() throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { throw AudioCaptureError.coreAudio("find the output device", status) }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw AudioCaptureError.coreAudio("read the output device", status) }
        return uid.takeRetainedValue() as String
    }
}

/// The "System Audio Recording" privacy permission (TCC service kTCCServiceAudioCapture).
///
/// macOS has no public API to check it, so this asks the TCC framework directly, as audio-capture apps commonly do.
/// If that private interface is unavailable, the state is reported as undetermined and macOS asks on first capture.
public enum AudioCapturePermission: Sendable, Equatable {
    case granted
    case denied
    case undetermined

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }
    nonisolated(unsafe) private static let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    public static var current: AudioCapturePermission {
        guard let framework, let symbol = dlsym(framework, "TCCAccessPreflight") else { return .undetermined }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }

    /// Shows the system prompt if the user has not decided yet. The completion runs on an arbitrary thread.
    public static func request(_ completion: @escaping @Sendable (Bool) -> Void) {
        guard let framework, let symbol = dlsym(framework, "TCCAccessRequest") else {
            completion(true)
            return
        }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in completion(granted) }
    }
}
