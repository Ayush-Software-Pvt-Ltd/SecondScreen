import CoreVideo
import Foundation

/// Streams one virtual display to one receiving device. Every method runs on the host queue.
///
/// A receiver may be connected over several paths at once (for example Thunderbolt and Wi-Fi); video goes over
/// the path the receiver activated, the others stay warm for instant failover. When all paths are gone the
/// virtual display is kept for a grace period, so windows do not jump back to the main screen on a brief drop.
final class ReceiverSession: @unchecked Sendable {
    let deviceId: String
    private(set) var hello: HelloMessage
    let queue: DispatchQueue
    private let log: AppLog

    var onStatusChange: ((ReceiverStatus) -> Void)?
    /// A tablet sent HELLO again on an existing connection (its app restarted while the cable stayed attached).
    var onPeerRestarted: ((MessageConnection, String?) -> Void)?
    var onEnded: ((ReceiverSession) -> Void)?
    /// The user clicked Stop in macOS's screen-recording indicator: they want sharing to end, not a retry.
    var onStoppedByUser: (() -> Void)?

    var preset: QualityPreset {
        didSet {
            guard preset != oldValue else { return }
            flow.maxInFlight = preset.maxFramesInFlight
            refreshBitrateRange(resetToInitial: true)
        }
    }

    private(set) var connections: [MessageConnection] = []
    private(set) var active: MessageConnection?

    private var displayInfo: DisplayInfoMessage?
    private var layout: VirtualDisplayLayout?
    private var virtualDisplay: VirtualDisplay?
    private var capturer: ScreenCapturer?
    private var capturerSettings: ScreenCapturer.Settings?
    private var capturerGeneration = 0
    private var encoder: VideoEncoder?
    private var encoderGeneration = 0
    private var streamStart: StreamStartMessage?
    private var nextStreamId: UInt32 = 0
    private var nextFrameId: UInt64 = 0

    private var flow: FlowController
    private var bitrate: BitrateController?
    private var latest: CapturedFrame?
    /// True while `latest` has not been encoded yet (a fresh capture rather than a refinement or repeat).
    private var latestIsFresh = false
    private var dirty = false
    private var needsKeyframe = true
    private var refinePasses = 0
    private var refineTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var graceTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var ended = false

    // Per-second counters.
    private var framesSent = 0
    private var bytesSent = 0
    private var skippedCaptures = 0
    private var captures = 0
    private var encodeDurations: [UInt64] = []
    /// Send time of each frame still awaiting its acknowledgement.
    private var sentAt: [UInt64: UInt64] = [:]
    /// Time from sending a frame to receiving its acknowledgement: network + receiver decode, without encoding.
    private var transits: [UInt64] = []
    /// Per-second minimum transit times of the last 10 seconds; their minimum is the uncongested baseline.
    private var transitMinima: [UInt64] = []
    private var receiverStats: StatsMessage?
    private var audioStart: AudioStartMessage?
    private var nextAudioStreamId: UInt32 = 0

    private(set) var status: ReceiverStatus

    static let fps = 60
    static let maxPendingBytes = 6 * 1024 * 1024

    init(hello: HelloMessage, queue: DispatchQueue, preset: QualityPreset) {
        self.deviceId = hello.deviceId
        self.hello = hello
        self.queue = queue
        self.preset = preset
        self.flow = FlowController(maxInFlight: preset.maxFramesInFlight)
        self.log = AppLog("Session \(hello.name)")
        self.status = ReceiverStatus(id: hello.deviceId, name: hello.name, platform: hello.platform, model: hello.model, phase: .connecting)
        startStatsTimer()
    }

    var isAndroid: Bool { hello.platform == "android" }

    // MARK: - Connections

    func attach(_ connection: MessageConnection, hello newHello: HelloMessage) {
        guard !ended else { connection.close(); return }
        hello = newHello
        status.name = newHello.name
        graceTimer?.cancel()
        graceTimer = nil
        connections.append(connection)
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection else { return }
            self.handle(message, from: connection)
        }
        connection.onClose = { [weak self, weak connection] error in
            guard let self, let connection else { return }
            self.connectionClosed(connection, error: error)
        }
        log.info("Path added: \(connection.linkKind.displayName) (\(connection.stream.remoteDescription)); \(connections.count) path(s)")
        if status.phase == .reconnecting { status.phase = .starting }
        publish()
    }

    private func connectionClosed(_ connection: MessageConnection, error: Error?) {
        connections.removeAll { $0 === connection }
        log.info("Path closed: \(connection.linkKind.displayName)\(error.map { " (\($0))" } ?? "")")
        if active === connection {
            active = nil
            flow.reset()
            // Promote the best remaining path right away; the receiver will confirm with its own ACTIVATE.
            if let next = connections.min(by: { $0.linkKind.preference < $1.linkKind.preference }) {
                activate(next)
            }
        }
        if connections.isEmpty {
            pausePipeline()
            status.phase = .reconnecting
            startGraceTimer()
        }
        publish()
    }

    private func startGraceTimer() {
        graceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Keep the display long enough to survive cable re-plugs and network hiccups.
        timer.schedule(deadline: .now() + (isAndroid ? 10 : 20))
        timer.setEventHandler { [weak self] in
            guard let self, self.connections.isEmpty else { return }
            self.log.info("No path came back; removing the virtual display")
            self.end()
        }
        timer.resume()
        graceTimer = timer
    }

    private func handle(_ message: WireMessage, from connection: MessageConnection) {
        do {
            switch message.type {
            case .displayInfo:
                updateDisplayInfo(try JSONCoding.decode(DisplayInfoMessage.self, from: message.payload))
            case .activate:
                let activation = try JSONCoding.decode(ActivateMessage.self, from: message.payload)
                if activation.active { activate(connection) }
            case .frameAck:
                let ack = try FrameAckMessage.parse(message.payload)
                guard connection === active, ack.streamId == streamStart?.streamId else { return }
                acknowledge(ack.frameId)
            case .keyframeRequest:
                let request = try JSONCoding.decode(KeyframeRequestMessage.self, from: message.payload)
                guard connection === active else { return }
                log.info("Keyframe requested: \(request.reason)")
                needsKeyframe = true
                flow.reset()
                trySubmit()
            case .stats:
                receiverStats = try JSONCoding.decode(StatsMessage.self, from: message.payload)
            case .hello:
                // Only unencrypted Android connections (USB) are reused by a restarted tablet app; an encrypted
                // connection belongs to one tablet session.
                guard isAndroid, connection.authentication == nil else { return }
                let tablet = try JSONCoding.decode(HelloMessage.self, from: message.payload)
                log.info("Tablet started a new session on \(connection.linkKind.displayName); restarting the stream")
                if active === connection {
                    active = nil
                    flow.reset()
                }
                onPeerRestarted?(connection, tablet.session)
            case .bye:
                connection.close()
            default:
                break
            }
        } catch {
            log.warning("Bad message \(message.type) from \(connection.linkKind.displayName): \(error)")
        }
    }

    private func activate(_ connection: MessageConnection) {
        guard connections.contains(where: { $0 === connection }) else { return }
        if active === connection, streamStart != nil { return }
        let previous = active?.linkKind
        active = connection
        if let audioStart { connection.sendJSON(.audioStart, audioStart) }
        flow.reset()
        needsKeyframe = true
        refreshBitrateRange(resetToInitial: previous != connection.linkKind)
        log.info("Video path: \(connection.linkKind.displayName)\(previous.map { " (was \($0.displayName))" } ?? "")")
        if let streamStart {
            connection.sendJSON(.streamStart, streamStart)
            trySubmit()
        } else {
            startPipelineIfPossible()
        }
        publish()
    }

    // MARK: - Display and pipeline

    private func updateDisplayInfo(_ info: DisplayInfoMessage) {
        let previous = displayInfo
        displayInfo = info
        status.supportsAudio = info.canPlayAudio
        let newLayout = DisplayModePlanner.layout(for: info, refreshRate: Double(Self.fps))
        log.info("Receiver panel \(info.pixelWidth)x\(info.pixelHeight) (\(info.orientation ?? "?")), codecs \(info.codecs)")

        if let virtualDisplay {
            if newLayout != layout {
                if !virtualDisplay.apply(newLayout) {
                    log.error("macOS rejected the new display modes")
                }
                layout = newLayout
            }
        } else {
            do {
                virtualDisplay = try VirtualDisplay(
                    name: hello.name,
                    serial: VirtualDisplay.serial(for: deviceId),
                    productID: isAndroid ? 0x5302 : 0x5301,
                    layout: newLayout,
                    onTerminated: { [weak self] in
                        guard let self else { return }
                        self.queue.async { self.log.warning("macOS terminated the virtual display") }
                    }
                )
                layout = newLayout
                status.displayID = virtualDisplay?.displayID
                log.info("Virtual display \(virtualDisplay!.displayID) created, default mode \(newLayout.modes[0].width)x\(newLayout.modes[0].height) pt")
            } catch {
                fail("\(error)")
                return
            }
        }
        if previous != info {
            startPipelineIfPossible()
        }
    }

    private func selectCodec() -> VideoCodec {
        let offered = displayInfo?.codecs ?? ["h264"]
        if offered.contains(VideoCodec.hevc.rawValue) { return .hevc }
        return .h264
    }

    private func startPipelineIfPossible() {
        guard !ended, let active, let layout, let virtualDisplay else { return }
        let colorSpace: StreamColorSpace = isAndroid ? .sRGB : .displayP3
        let codec = selectCodec()

        let bitrateRange = preset.bitrateRange(link: active.linkKind, width: layout.streamWidth, height: layout.streamHeight, fps: Self.fps)
        if bitrate == nil {
            bitrate = BitrateController(
                initial: preset.initialBitrate(link: active.linkKind, width: layout.streamWidth, height: layout.streamHeight, fps: Self.fps),
                range: bitrateRange
            )
        } else {
            bitrate?.updateRange(bitrateRange)
        }

        let configuration = VideoEncoder.Configuration(
            codec: codec,
            width: layout.streamWidth,
            height: layout.streamHeight,
            fps: Self.fps,
            bitrate: bitrate?.bitrate ?? bitrateRange.upperBound,
            colorSpace: colorSpace
        )
        if encoder?.configuration.width != configuration.width || encoder?.configuration.height != configuration.height
            || encoder?.configuration.codec != configuration.codec || encoder?.configuration.colorSpace != configuration.colorSpace {
            encoder?.invalidate()
            encoderGeneration += 1
            let generation = encoderGeneration
            do {
                encoder = try VideoEncoder(
                    configuration: configuration,
                    onFrame: { [weak self] frame in
                        guard let self else { return }
                        self.queue.async { self.encoded(frame, generation: generation) }
                    },
                    onError: { [weak self] error in
                        guard let self else { return }
                        self.queue.async { self.encoderFailed(error, generation: generation) }
                    }
                )
            } catch {
                fail("\(error)")
                return
            }
            nextStreamId &+= 1
            streamStart = StreamStartMessage(
                streamId: nextStreamId,
                codec: codec,
                width: configuration.width,
                height: configuration.height,
                fps: Self.fps,
                colorSpace: colorSpace.rawValue,
                fullRange: true
            )
            flow.reset()
            needsKeyframe = true
            log.info("Encoder: \(codec.rawValue) \(configuration.width)x\(configuration.height) @ \(configuration.bitrate / 1_000_000) Mbps")
        }
        if let streamStart {
            active.sendJSON(.streamStart, streamStart)
        }

        let settings = ScreenCapturer.Settings(width: layout.streamWidth, height: layout.streamHeight, fps: Self.fps, colorSpace: colorSpace)
        if let capturer, capturer.displayID == virtualDisplay.displayID {
            if capturerSettings != settings {
                capturerSettings = settings
                Task { try? await capturer.update(settings) }
            }
        } else {
            startCapturer(displayID: virtualDisplay.displayID, settings: settings)
        }
        status.phase = latest == nil ? .starting : .streaming
        status.message = nil
        trySubmit()
    }

    private func startCapturer(displayID: CGDirectDisplayID, settings: ScreenCapturer.Settings) {
        capturerGeneration += 1
        let generation = capturerGeneration
        let capturer = ScreenCapturer(
            displayID: displayID,
            settings: settings,
            onFrame: { [weak self] frame in
                guard let self else { return }
                self.queue.async { self.captured(frame, generation: generation) }
            },
            onStop: { [weak self] error in
                guard let self else { return }
                self.queue.async { self.captureStopped(error, generation: generation) }
            }
        )
        self.capturer = capturer
        capturerSettings = settings
        Task { [weak self] in
            do {
                try await capturer.start()
            } catch {
                guard let self else { return }
                self.queue.async { self.captureStopped(error, generation: generation) }
            }
        }
    }

    private func captureStopped(_ error: Error, generation: Int) {
        guard generation == capturerGeneration, !ended else { return }
        capturer = nil
        capturerSettings = nil
        if case ScreenCaptureError.stoppedByUser = error {
            onStoppedByUser?()
            return
        }
        if case ScreenCaptureError.permissionDenied = error {
            fail(ScreenCaptureError.permissionDenied.description)
        } else {
            status.message = "\(error)"
            publish()
        }
        // Retry: permission may be granted later, or the display may have been reconfigured.
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2)
        timer.setEventHandler { [weak self] in self?.startPipelineIfPossible() }
        timer.resume()
        retryTimer = timer
    }

    private func pausePipeline() {
        capturerGeneration += 1
        if let capturer {
            Task { await capturer.stop() }
        }
        capturer = nil
        capturerSettings = nil
        encoder?.invalidate()
        encoder = nil
        encoderGeneration += 1
        streamStart = nil
        latest = nil
        dirty = false
        refineTimer?.cancel()
        refineTimer = nil
        retryTimer?.cancel()
        retryTimer = nil
        flow.reset()
    }

    private func fail(_ message: String) {
        log.error(message)
        status.phase = .failed
        status.message = message
        publish()
    }

    // MARK: - Frames

    private func captured(_ frame: CapturedFrame, generation: Int) {
        guard generation == capturerGeneration else { return }
        latest = frame
        latestIsFresh = true
        dirty = true
        refinePasses = 0
        captures += 1
        if !flow.canSubmit { skippedCaptures += 1 }
        if status.phase != .streaming {
            status.phase = .streaming
            publish()
        }
        trySubmit()
    }

    private func trySubmit() {
        guard let encoder, let active, let latest, dirty || needsKeyframe else { return }
        guard flow.canSubmit, active.pendingWriteBytes < Self.maxPendingBytes else { return }
        nextFrameId += 1
        let now = MonotonicClock.nanoseconds()
        flow.didSubmit(frameId: nextFrameId, at: now)
        // Refinements and repeated keyframes show a picture that has been on screen for a while; timestamp them now so
        // latency statistics measure the pipeline, not how long the screen stayed still.
        let captureTime = latestIsFresh ? latest.captureTimeNanos : now
        latestIsFresh = false
        encoder.encode(latest.pixelBuffer, frameId: nextFrameId, captureTimeNanos: captureTime, forceKeyframe: needsKeyframe)
        needsKeyframe = false
        dirty = false
        scheduleRefine()
    }

    /// After the screen settles, encode the last frame again a couple of times: each pass refines the
    /// residual of static content, so text converges to full sharpness even after a burst of motion.
    private func scheduleRefine() {
        refineTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, !self.dirty, self.latest != nil, self.refinePasses < 2 else { return }
            self.refinePasses += 1
            self.dirty = true
            self.trySubmit()
        }
        timer.resume()
        refineTimer = timer
    }

    private func encoded(_ frame: EncodedFrame, generation: Int) {
        guard generation == encoderGeneration, let active, let streamStart else { return }
        let packet = VideoFramePacket(
            streamId: streamStart.streamId,
            frameId: frame.frameId,
            captureTimeNanos: frame.captureTimeNanos,
            isKeyframe: frame.isKeyframe,
            parameterSets: frame.parameterSets,
            nalUnits: frame.nalUnits
        )
        let payload = packet.serialized()
        active.send(.videoFrame, payload)
        sentAt[frame.frameId] = MonotonicClock.nanoseconds()
        encodeDurations.append(frame.encodeDurationNanos)
        framesSent += 1
        bytesSent += payload.count
    }

    private func encoderFailed(_ error: Error, generation: Int) {
        guard generation == encoderGeneration else { return }
        log.error("\(error); recreating encoder")
        encoder?.invalidate()
        encoder = nil
        startPipelineIfPossible()
    }

    private func acknowledge(_ frameId: UInt64) {
        let now = MonotonicClock.nanoseconds()
        flow.didAcknowledge(frameId: frameId, at: now)
        if let sent = sentAt.removeValue(forKey: frameId), now >= sent {
            transits.append(now - sent)
        }
        // Frames older than the acknowledged one will never be acknowledged individually.
        if sentAt.count > 64 { sentAt = sentAt.filter { $0.key > frameId } }
        trySubmit()
    }

    // MARK: - Sound

    /// The receiver can play sound and there is a path to send it on.
    var canPlayAudio: Bool { !ended && active != nil && displayInfo?.canPlayAudio == true }
    var isSendingAudio: Bool { audioStart != nil }

    func startAudio() {
        guard audioStart == nil else { return }
        nextAudioStreamId &+= 1
        let start = AudioStartMessage(streamId: nextAudioStreamId)
        audioStart = start
        active?.sendJSON(.audioStart, start)
        status.playsSound = true
        log.info("Sending this Mac's sound")
    }

    func stopAudio() {
        guard let audioStart else { return }
        self.audioStart = nil
        active?.sendJSON(.audioStop, AudioStopMessage(streamId: audioStart.streamId))
        status.playsSound = false
        log.info("Stopped sending sound")
    }

    func sendAudio(_ audio: CapturedAudio) {
        guard let audioStart, let active else { return }
        let packet = AudioFramePacket(streamId: audioStart.streamId, captureTimeNanos: audio.captureTimeNanos, pcm: audio.pcm)
        active.send(.audioFrame, packet.serialized())
    }

    // MARK: - Rate control and status

    private func refreshBitrateRange(resetToInitial: Bool) {
        guard let active, let layout else { return }
        let range = preset.bitrateRange(link: active.linkKind, width: layout.streamWidth, height: layout.streamHeight, fps: Self.fps)
        if resetToInitial || bitrate == nil {
            bitrate = BitrateController(
                initial: preset.initialBitrate(link: active.linkKind, width: layout.streamWidth, height: layout.streamHeight, fps: Self.fps),
                range: range
            )
            transitMinima.removeAll()
        } else {
            bitrate?.updateRange(range)
        }
        if let value = bitrate?.bitrate { encoder?.setBitrate(value) }
    }

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.statsTick() }
        timer.resume()
        statsTimer = timer
    }

    private func statsTick() {
        let now = MonotonicClock.nanoseconds()
        flow.expire(olderThan: 2_000_000_000, now: now)

        // Congestion means the path cannot carry the bitrate: frames queue up in the network (transit time grows
        // well beyond the recent uncongested baseline) or in our send buffer. Slow encoding is not congestion.
        let pending = active?.pendingWriteBytes ?? 0
        var congested = pending > 2 * 1024 * 1024
        let transitSorted = transits.sorted()
        var transitP90: UInt64 = 0
        if let minimum = transitSorted.first {
            transitP90 = transitSorted[min(transitSorted.count - 1, transitSorted.count * 9 / 10)]
            transitMinima.append(minimum)
            if transitMinima.count > 10 { transitMinima.removeFirst(transitMinima.count - 10) }
            let baseline = transitMinima.min() ?? minimum
            if transitP90 > baseline + 30_000_000 && transitP90 > baseline * 2 {
                congested = true
            }
        }
        if framesSent > 0, let newBitrate = bitrate?.evaluate(congested: congested) {
            encoder?.setBitrate(newBitrate)
            log.info("Bitrate -> \(newBitrate / 1_000_000) Mbps (\(congested ? "congested" : "headroom"))")
        }
        if framesSent > 0 {
            let encodeSorted = encodeDurations.sorted()
            let encodeAvg = encodeSorted.isEmpty ? 0 : Double(encodeSorted.reduce(0, +)) / Double(encodeSorted.count) / 1e6
            let encodeP90 = encodeSorted.isEmpty ? 0 : Double(encodeSorted[min(encodeSorted.count - 1, encodeSorted.count * 9 / 10)]) / 1e6
            log.debug(String(format: "sent %d/%d captures (skipped %d) | encode avg %.1f p90 %.1f ms | transit p90 %.1f ms | in flight %d | pending %d KB | %.1f Mbps | receiver latency %.1f ms",
                             framesSent, captures, skippedCaptures, encodeAvg, encodeP90, Double(transitP90) / 1e6, flow.count, pending / 1024, Double(bytesSent * 8) / 1e6, receiverStats?.latencyMs ?? -1))
        }

        status.fps = Double(framesSent)
        status.isIdle = captures < 12 && skippedCaptures == 0
        status.bitrateMbps = Double(bytesSent * 8) / 1_000_000
        status.targetBitrateMbps = Double(bitrate?.bitrate ?? 0) / 1_000_000
        status.link = active?.linkKind
        status.standbyLinks = connections.filter { $0 !== active }.map(\.linkKind).sorted { $0.preference < $1.preference }
        status.streamWidth = streamStart?.width
        status.streamHeight = streamStart?.height
        status.codec = streamStart?.codec
        status.rttMs = active?.clock.latestRTTMilliseconds
        status.latencyMs = receiverStats?.latencyMs
        status.batteryPercent = receiverStats?.batteryPercent
        status.charging = receiverStats?.charging
        status.chargingWatts = receiverStats?.chargingWatts
        publish()

        framesSent = 0
        bytesSent = 0
        skippedCaptures = 0
        captures = 0
        encodeDurations.removeAll(keepingCapacity: true)
        transits.removeAll(keepingCapacity: true)
    }

    private func publish() {
        onStatusChange?(status)
    }

    // MARK: - Lifecycle

    func end() {
        guard !ended else { return }
        stopAudio()
        ended = true
        pausePipeline()
        statsTimer?.cancel()
        graceTimer?.cancel()
        retryTimer?.cancel()
        for connection in connections {
            connection.sendJSON(.bye, ByeMessage(reason: "Host stopped sharing"))
            connection.close()
        }
        connections.removeAll()
        active = nil
        virtualDisplay?.invalidate()
        virtualDisplay = nil
        status.displayID = nil
        onEnded?(self)
    }
}
