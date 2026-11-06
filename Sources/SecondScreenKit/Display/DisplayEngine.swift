import Foundation
import Network

public struct DiscoveredHost: Identifiable, Sendable, Equatable {
    public let id: String
    public var name: String
    public var model: String
    public var isPaired: Bool
    public var links: [LinkKind]
}

public struct DisplayStatus: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case searching
        case paused
        case connecting(String)
        case pairing(String)
        case waitingForStream(String)
        case streaming(String)
        case failed(String)
    }

    public var phase: Phase = .searching
    public var hosts: [DiscoveredHost] = []
    public var hostName: String?
    public var activeLink: LinkKind?
    public var standbyLinks: [LinkKind] = []
    public var fps: Double = 0
    public var latencyMs: Double?
    public var rttMs: Double?
    public var bitrateMbps: Double = 0
    public var streamWidth: Int?
    public var streamHeight: Int?
    public var codec: VideoCodec?
    public var problem: String?

    public init() {}
}

@MainActor
public protocol DisplayEngineDelegate: AnyObject {
    func displayEngine(didUpdate status: DisplayStatus)
    func displayEngine(streamDidStart stream: StreamStartMessage)
    func displayEngineStreamDidStop()
    func displayEngine(showPairingCode code: String, hostName: String)
    func displayEngine(pairingFinished success: Bool, message: String?)
}

/// The "be a second screen" side for Macs.
///
/// Finds the paired host with Bonjour and keeps one connection per physical path (Thunderbolt Bridge, Ethernet,
/// Wi-Fi). Video flows over the best path; the others stay connected so unplugging a cable fails over in about a
/// second, and plugging it in moves the video back without the host's windows moving.
public final class DisplayEngine: @unchecked Sendable {
    public let queue = DispatchQueue(label: "app.secondscreen.display", qos: .userInteractive)
    private let decodeQueue = DispatchQueue(label: "app.secondscreen.decode", qos: .userInteractive)
    @MainActor public weak var delegate: DisplayEngineDelegate?

    private let identity: LocalIdentity
    private let trust: TrustStore
    private let options: LaunchOptions
    private let log = AppLog("Display")

    // Queue-confined state.
    private var running = false
    private var browser: NWBrowser?
    private var hosts: [String: BrowsedHost] = [:]
    private var targetId: String?
    private var paused = false
    private var paths: [String: Path] = [:]
    private var retry: [String: (notBefore: UInt64, delay: Double)] = [:]
    private var activeKey: String?
    private var pairingKey: String?
    private var pairing: PairingSession?
    private var streamStart: StreamStartMessage?
    private var displayInfo: DisplayInfoMessage
    private var status = DisplayStatus()
    private var statsTimer: DispatchSourceTimer?
    private var noPathSince: UInt64?
    private var presentedCount = 0
    private var latencies: [Double] = []
    /// Per-frame timing for diagnostics: frame id -> (received, decode duration, decoded) on the local clock.
    private var frameTimings: [UInt64: (received: UInt64, decodeNanos: UInt64, decodedAt: UInt64)] = [:]
    private var stageSamples: [(network: Double, decode: Double, present: Double)] = []
    private var receivedAt: [UInt64: UInt64] = [:]
    private let timingLock = NSLock()
    private var bytesReceived = 0
    private var lastKeyframeRequest: UInt64 = 0

    // Decode-queue-confined state.
    private var decoder: VideoDecoder?
    private var decodingStreamId: UInt32 = 0
    private var lastFrameId: UInt64 = 0

    private var streamingActivity: NSObjectProtocol?
    /// Keeps App Nap from stretching connection timers while this Mac waits for its host (it may sit in the
    /// background, behind other windows). Idle system sleep stays allowed.
    private var connectingActivity: NSObjectProtocol?
    private var debugSignal: DispatchSourceSignal?
    private let rendererLock = NSLock()
    private var _renderer: MetalRenderer?
    private let audio = AudioPlayer()

    private struct BrowsedHost {
        var id: String
        var name: String
        var model: String
        var serviceName: String
        var serviceDomain: String
        var interfaces: [String: NWInterface]
        /// Development: a fixed host:port instead of a Bonjour service.
        var directEndpoint: NWEndpoint?
    }

    static let directHostKey = "direct"
    /// Device id the directly connected host reported (development mode only).
    private var directHostId: String?

    private final class Path {
        let key: String
        let connection: MessageConnection
        var hello: HelloMessage?
        var ready = false

        init(key: String, connection: MessageConnection) {
            self.key = key
            self.connection = connection
        }
    }

    public init(identity: LocalIdentity, trust: TrustStore, displayInfo: DisplayInfoMessage, options: LaunchOptions = .current) {
        self.identity = identity
        self.trust = trust
        self.displayInfo = displayInfo
        self.options = options
    }

    // MARK: - Public API (any thread)

    public var renderer: MetalRenderer? {
        get { rendererLock.withLock { _renderer } }
        set {
            rendererLock.withLock { _renderer = newValue }
            newValue?.onPresented = { [weak self] presented in
                guard let self else { return }
                self.queue.async { self.framePresented(presented) }
            }
        }
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            connectingActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Waiting to show another Mac's screen")
            if let direct = options.directConnect {
                startDirect(direct)
            } else {
                startBrowser()
            }
            startStatsTimer()
            installDebugHooks()
            publish()
        }
    }

    /// Debug builds: `kill -USR1 <pid>` drops the active path, like unplugging the cable it runs over.
    private func installDebugHooks() {
        #if DEBUG
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, let key = self.activeKey, let path = self.paths[key] else { return }
            self.log.info("Debug: dropping the active path \(key)")
            path.connection.close(error: StreamError.closed)
        }
        source.resume()
        debugSignal = source
        #endif
    }

    public func stop() {
        queue.async { [self] in
            running = false
            if let connectingActivity { ProcessInfo.processInfo.endActivity(connectingActivity) }
            connectingActivity = nil
            browser?.cancel()
            browser = nil
            statsTimer?.cancel()
            statsTimer = nil
            closeAllPaths()
        }
    }

    /// Connects to (or starts pairing with) a host the user picked.
    public func connect(hostId: String) {
        queue.async { [self] in
            targetId = hostId
            paused = false
            retry.removeAll()
            status.problem = nil
            reconcile()
            publish()
        }
    }

    /// Stops showing the host's screen until `resume()` or `connect(hostId:)`.
    public func pause() {
        queue.async { [self] in
            paused = true
            closeAllPaths()
            publish()
        }
    }

    public func resume() {
        queue.async { [self] in
            paused = false
            retry.removeAll()
            status.problem = nil
            selectTargetIfNeeded()
            reconcile()
            publish()
        }
    }

    public func respondToPairing(accepted: Bool) {
        queue.async { [self] in
            guard let pairing, let key = pairingKey, let path = paths[key] else { return }
            process(pairing.userResponded(accepted: accepted), path: path)
        }
    }

    public func forget(hostId: String) {
        trust.removePaired(deviceId: hostId)
        queue.async { [self] in
            if targetId == hostId {
                targetId = nil
                closeAllPaths()
            }
            selectTargetIfNeeded()
            publish()
        }
    }

    public func updateDisplayInfo(_ info: DisplayInfoMessage) {
        queue.async { [self] in
            guard info != displayInfo else { return }
            displayInfo = info
            for path in paths.values where path.ready {
                path.connection.sendJSON(.displayInfo, info)
            }
        }
    }

    // MARK: - Discovery

    private func startBrowser() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: WireProtocol.bonjourServiceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.updateHosts(results)
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let error):
                self.log.error("Browser failed: \(error)")
                self.browser = nil
                self.queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.running, self.browser == nil else { return }
                    self.startBrowser()
                }
            case .waiting(let error):
                self.log.warning("Browser waiting: \(error)")
                self.status.problem = "Allow SecondScreen to find devices on your local network in System Settings > Privacy & Security > Local Network."
                self.publish()
            case .ready:
                if self.status.problem?.contains("Local Network") == true {
                    self.status.problem = nil
                    self.publish()
                }
            default:
                break
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func startDirect(_ address: String) {
        let parts = address.split(separator: ":")
        guard parts.count == 2, let port = NWEndpoint.Port(String(parts[1])) else {
            log.error("Invalid --connect address \(address)")
            return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(String(parts[0])), port: port)
        hosts[Self.directHostKey] = BrowsedHost(id: Self.directHostKey, name: address, model: "", serviceName: address, serviceDomain: "", interfaces: [:], directEndpoint: endpoint)
        targetId = Self.directHostKey
        log.info("Connecting directly to \(address)")
        reconcile()
    }

    /// The device id to look up in the trust store for the current target.
    private var targetDeviceId: String? {
        targetId == Self.directHostKey ? directHostId : targetId
    }

    private func updateHosts(_ results: Set<NWBrowser.Result>) {
        var updated: [String: BrowsedHost] = [:]
        for result in results {
            guard case let .service(name, _, domain, _) = result.endpoint,
                  case let .bonjour(txt) = result.metadata,
                  let id = txt["id"], id != identity.fingerprint else { continue }
            var host = updated[id] ?? BrowsedHost(id: id, name: name, model: txt["model"] ?? "", serviceName: name, serviceDomain: domain, interfaces: [:])
            for interface in result.interfaces {
                host.interfaces[interface.name] = interface
            }
            updated[id] = host
        }
        let changed = updated.mapValues { Set($0.interfaces.keys) } != hosts.mapValues { Set($0.interfaces.keys) }
        hosts = updated
        if changed {
            log.info("Hosts: " + hosts.values.map { "\($0.name) via \($0.interfaces.keys.sorted().joined(separator: ","))" }.joined(separator: "; "))
        }
        selectTargetIfNeeded()
        reconcile()
        publish()
    }

    private func selectTargetIfNeeded() {
        if let targetId, hosts[targetId] != nil { return }
        if let paired = hosts.values.first(where: { trust.pairedPeer(deviceId: $0.id) != nil }) {
            targetId = paired.id
        } else if options.autoAccept, let first = hosts.values.min(by: { $0.name < $1.name }) {
            targetId = first.id // automated tests: pair with the first host found
        }
    }

    // MARK: - Paths

    private func desiredInterfaces(for host: BrowsedHost, trusted: Bool) -> [String: NWInterface] {
        var bestPerKind: [LinkKind: NWInterface] = [:]
        for interface in host.interfaces.values.sorted(by: { $0.name < $1.name }) {
            let kind = LinkKind.classify(interface)
            if bestPerKind[kind] == nil { bestPerKind[kind] = interface }
        }
        // A loopback path means the host is this Mac; other paths would just be detours.
        if let loopback = bestPerKind[.loopback], !options.allPaths { bestPerKind = [.loopback: loopback] }
        var chosen = Array(bestPerKind)
        if !trusted {
            // Pair over one path only; the others join once pairing succeeded.
            chosen = Array(chosen.sorted { $0.key.preference < $1.key.preference }.prefix(1))
        }
        return Dictionary(uniqueKeysWithValues: chosen.map { ($0.value.name, $0.value) })
    }

    private func reconcile() {
        guard running else { return }
        guard !paused, let targetId, let host = hosts[targetId] else {
            if paused || targetId == nil { closeAllPaths() }
            return
        }
        if let endpoint = host.directEndpoint {
            let now = MonotonicClock.nanoseconds()
            if paths[Self.directHostKey] == nil, (retry[Self.directHostKey]?.notBefore ?? 0) <= now {
                openPath(key: Self.directHostKey, endpoint: endpoint, interface: nil, hostName: host.name)
            }
            return
        }
        let trusted = targetDeviceId.flatMap { trust.pairedPeer(deviceId: $0) } != nil
        let desired = desiredInterfaces(for: host, trusted: trusted || pairing != nil)
        for (key, path) in paths where desired[key] == nil && key != pairingKey {
            path.connection.close()
            paths[key] = nil
        }
        let now = MonotonicClock.nanoseconds()
        for (name, interface) in desired where paths[name] == nil {
            if let gate = retry[name], gate.notBefore > now { continue }
            let endpoint = NWEndpoint.service(name: host.serviceName, type: WireProtocol.bonjourServiceType, domain: host.serviceDomain, interface: nil)
            openPath(key: name, endpoint: endpoint, interface: interface, hostName: host.name)
        }
    }

    private func openPath(key: String, endpoint: NWEndpoint, interface: NWInterface?, hostName: String) {
        let stream = SecureStream(inner: TCPStream(endpoint: endpoint, interface: interface), role: .initiator, identity: identity)
        let connection = MessageConnection(stream: stream, queue: queue)
        let path = Path(key: key, connection: connection)
        paths[key] = path
        log.info("Connecting to \(hostName) via \(key) (\(interface.map { LinkKind.classify($0).displayName } ?? "direct"))")
        connection.onReady = { [weak self, weak connection] in
            guard let self, let connection else { return }
            connection.sendJSON(.hello, HelloMessage(
                appVersion: DeviceInfo.appVersion,
                deviceId: self.identity.fingerprint,
                name: DeviceInfo.computerName,
                model: DeviceInfo.modelIdentifier,
                platform: "macos",
                role: .display
            ))
        }
        connection.onMessage = { [weak self, weak path] message in
            guard let self, let path else { return }
            self.handle(message, path: path)
        }
        connection.onClose = { [weak self, weak path] error in
            guard let self, let path else { return }
            self.pathClosed(path, error: error)
        }
        connection.start()
        if status.hostName == nil || activeKey == nil {
            status.hostName = hostName
            if case .streaming = status.phase {} else { status.phase = .connecting(hostName) }
        }
    }

    private func pathClosed(_ path: Path, error: Error?) {
        guard paths[path.key] === path else { return }
        paths[path.key] = nil
        log.info("Path \(path.key) closed\(error.map { ": \($0)" } ?? "")")
        let previous = retry[path.key]?.delay ?? 0.5
        let delay = path.ready ? 0.5 : min(previous * 2, 8)
        retry[path.key] = (MonotonicClock.nanoseconds() + UInt64(delay * 1_000_000_000), delay)

        if path.key == pairingKey {
            pairingKey = nil
            pairing = nil
            notifyPairingFinished(false, "The connection to the other Mac was lost.")
        }
        if path.key == activeKey {
            activeKey = nil
            chooseActivePath()
        }
        if !paths.values.contains(where: \.ready), noPathSince == nil {
            noPathSince = MonotonicClock.nanoseconds()
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.reconcile() }
        publish()
    }

    private func closeAllPaths() {
        for path in paths.values { path.connection.close() }
        paths.removeAll()
        activeKey = nil
        pairingKey = nil
        pairing = nil
        stopStream()
    }

    private func chooseActivePath() {
        let ready = paths.values.filter(\.ready).sorted { $0.connection.linkKind.preference < $1.connection.linkKind.preference }
        guard let best = ready.first else { return }
        noPathSince = nil
        if activeKey != best.key {
            activeKey = best.key
            log.info("Video path -> \(best.connection.linkKind.displayName) (\(best.key))")
            best.connection.sendJSON(.activate, ActivateMessage(active: true))
        }
        if let hello = best.hello {
            status.hostName = hello.name
            status.phase = streamStart == nil ? .waitingForStream(hello.name) : .streaming(hello.name)
        }
        publish()
    }

    // MARK: - Messages

    private func handle(_ message: WireMessage, path: Path) {
        do {
            switch message.type {
            case .hello:
                let hello = try JSONCoding.decode(HelloMessage.self, from: message.payload)
                let expected = targetId == Self.directHostKey ? hello.deviceId : targetId
                guard hello.role == .host, hello.deviceId == expected,
                      path.connection.authentication?.remoteDeviceId == hello.deviceId else {
                    throw StreamError.protocolViolation("unexpected host identity")
                }
                if targetId == Self.directHostKey {
                    directHostId = hello.deviceId
                    hosts[Self.directHostKey]?.name = hello.name
                }
                path.hello = hello
            case .sessionState:
                handleSessionState(try JSONCoding.decode(SessionStateMessage.self, from: message.payload), path: path)
            case .pair:
                guard let pairing, path.key == pairingKey else { return }
                process(pairing.handle(try JSONCoding.decode(PairMessage.self, from: message.payload)), path: path)
            case .streamStart:
                guard path.ready else { return }
                handleStreamStart(try JSONCoding.decode(StreamStartMessage.self, from: message.payload))
            case .videoFrame:
                guard path.ready else { return }
                handleVideo(message.payload, path: path)
            case .streamStop:
                stopStream()
            case .audioStart:
                guard path.ready else { return }
                let start = try JSONCoding.decode(AudioStartMessage.self, from: message.payload)
                audio.start(start, targetSeconds: path.connection.linkKind.isCable || path.connection.linkKind == .loopback ? 0.03 : 0.05)
            case .audioFrame:
                guard path.ready else { return }
                audio.push(try AudioFramePacket.parse(message.payload))
            case .audioStop:
                audio.stop()
            case .bye:
                let bye = try? JSONCoding.decode(ByeMessage.self, from: message.payload)
                log.info("Host said goodbye: \(bye?.reason ?? "")")
                path.connection.close()
            default:
                break
            }
        } catch {
            log.warning("Closing path \(path.key): \(error)")
            path.connection.close(error: error)
        }
    }

    private func handleSessionState(_ state: SessionStateMessage, path: Path) {
        guard let hello = path.hello, let auth = path.connection.authentication else { return }
        switch state.state {
        case .pairing:
            guard pairing == nil else { return }
            pairingKey = path.key
            let session = PairingSession(role: .display, handshakeHash: auth.handshakeHash)
            pairing = session
            status.phase = .pairing(hello.name)
            process(session.start(), path: path)
            publish()
        case .ready:
            guard trust.pairedPeer(publicKey: auth.remoteStaticKey) != nil else {
                status.phase = .failed(hello.name)
                status.problem = "\(hello.name) remembers this Mac, but this Mac does not remember it. On \(hello.name), open SecondScreen, forget this display and pair again."
                paused = true
                closeAllPaths()
                publish()
                return
            }
            path.ready = true
            retry[path.key] = nil
            path.connection.sendJSON(.displayInfo, displayInfo)
            log.info("Path \(path.key) ready (\(path.connection.linkKind.displayName))")
            chooseActivePath()
            reconcile() // bring up the remaining paths now that we are paired
        case .awaitingApproval:
            status.phase = .connecting(hello.name)
            publish()
        case .denied:
            status.phase = .failed(hello.name)
            status.problem = state.message ?? "\(hello.name) did not accept this display."
            paused = true
            closeAllPaths()
            publish()
        }
    }

    private func process(_ events: [PairingSession.Event], path: Path) {
        for event in events {
            switch event {
            case .send(let message):
                path.connection.sendJSON(.pair, message)
            case .showCode(let code):
                if options.autoAccept, let pairing {
                    process(pairing.userResponded(accepted: true), path: path)
                } else {
                    let name = path.hello?.name ?? "the other Mac"
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.delegate?.displayEngine(showPairingCode: code, hostName: name) }
                    }
                }
            case .paired:
                guard let hello = path.hello, let auth = path.connection.authentication else { continue }
                trust.addPaired(PairedPeer(publicKey: auth.remoteStaticKey, name: hello.name, role: .host, platform: hello.platform))
                log.info("Paired with \(hello.name)")
                pairing = nil
                pairingKey = nil
                notifyPairingFinished(true, nil)
            case .failed(let reason):
                pairing = nil
                pairingKey = nil
                status.phase = .failed(path.hello?.name ?? "")
                status.problem = reason
                paused = true
                notifyPairingFinished(false, reason)
                path.connection.close()
                publish()
            }
        }
    }

    private func notifyPairingFinished(_ success: Bool, _ message: String?) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.displayEngine(pairingFinished: success, message: message) }
        }
    }

    // MARK: - Video

    private func handleStreamStart(_ start: StreamStartMessage) {
        let isNew = streamStart.map { $0.streamId != start.streamId || $0.width != start.width || $0.height != start.height || $0.codec != start.codec } ?? true
        streamStart = start
        status.streamWidth = start.width
        status.streamHeight = start.height
        status.codec = start.codec
        if let name = status.hostName { status.phase = .streaming(name) }
        guard isNew else { return }
        log.info("Stream \(start.streamId): \(start.codec.rawValue) \(start.width)x\(start.height) \(start.colorSpace)")
        if streamingActivity == nil {
            streamingActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Showing another Mac's screen")
        }
        let colorSpace = StreamColorSpace(rawValue: start.colorSpace) ?? .displayP3
        renderer?.setColorSpace(colorSpace)
        decodeQueue.async { [self] in
            decoder?.invalidate()
            decodingStreamId = start.streamId
            lastFrameId = 0
            decoder = VideoDecoder(codec: start.codec) { [weak self] frame in
                self?.decoded(frame, streamId: start.streamId)
            }
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.displayEngine(streamDidStart: start) }
        }
        publish()
    }

    private func handleVideo(_ payload: Data, path: Path) {
        bytesReceived += payload.count
        let connection = path.connection
        let arrival = MonotonicClock.nanoseconds()
        decodeQueue.async { [self] in
            guard let decoder else { return }
            do {
                let packet = try VideoFramePacket.parse(payload)
                // Frame ids increase across paths, so late frames from a previous path are discarded.
                guard packet.streamId == decodingStreamId, packet.frameId > lastFrameId else { return }
                lastFrameId = packet.frameId
                timingLock.withLock { receivedAt[packet.frameId] = arrival }
                currentAckConnection = connection
                try decoder.decode(packet)
                if decoder.needsKeyframe { requestKeyframe(reason: "waiting for keyframe", on: connection) }
            } catch {
                log.warning("Decode problem: \(error)")
                requestKeyframe(reason: "\(error)", on: connection)
            }
        }
    }

    /// Set on the decode queue right before decoding; the decoder calls back synchronously on the same queue.
    private var currentAckConnection: MessageConnection?

    private func decoded(_ frame: DecodedFrame, streamId: UInt32) {
        timingLock.withLock {
            if let arrival = receivedAt.removeValue(forKey: frame.frameId) {
                frameTimings[frame.frameId] = (arrival, frame.decodeDurationNanos, frame.decodedAt)
            }
            if receivedAt.count > 120 { receivedAt.removeAll() }
            if frameTimings.count > 120 { frameTimings = frameTimings.filter { $0.key + 60 > frame.frameId } }
        }
        renderer?.submit(frame)
        currentAckConnection?.send(.frameAck, FrameAckMessage(streamId: streamId, frameId: frame.frameId).serialized())
    }

    private func requestKeyframe(reason: String, on connection: MessageConnection) {
        queue.async { [self] in
            let now = MonotonicClock.nanoseconds()
            guard now - lastKeyframeRequest > 400_000_000, let streamStart else { return }
            lastKeyframeRequest = now
            connection.sendJSON(.keyframeRequest, KeyframeRequestMessage(streamId: streamStart.streamId, reason: reason))
        }
    }

    private func stopStream() {
        audio.stop()
        guard streamStart != nil else { return }
        streamStart = nil
        if let activity = streamingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            streamingActivity = nil
        }
        decodeQueue.async { [self] in
            decoder?.invalidate()
            decoder = nil
            decodingStreamId = 0
        }
        renderer?.clear()
        status.fps = 0
        status.latencyMs = nil
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.displayEngineStreamDidStop() }
        }
        publish()
    }

    private func framePresented(_ frame: PresentedFrame) {
        presentedCount += 1
        guard let key = activeKey, let path = paths[key],
              let captureLocal = path.connection.clock.localTime(fromRemote: frame.captureTimeNanos),
              frame.presentedAtNanos > captureLocal else { return }
        let latency = Double(frame.presentedAtNanos - captureLocal) / 1_000_000
        if latency < 2000 { latencies.append(latency) }
        if let timing = timingLock.withLock({ frameTimings.removeValue(forKey: frame.frameId) }), timing.received > captureLocal {
            stageSamples.append((
                network: Double(timing.received - captureLocal) / 1e6,
                decode: Double(timing.decodeNanos) / 1e6,
                present: Double(frame.presentedAtNanos > timing.decodedAt ? frame.presentedAtNanos - timing.decodedAt : 0) / 1e6
            ))
        }
    }

    // MARK: - Status

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.statsTick() }
        timer.resume()
        statsTimer = timer
    }

    private func statsTick() {
        let active = activeKey.flatMap { paths[$0] }
        status.fps = Double(presentedCount)
        status.latencyMs = latencies.isEmpty ? nil : latencies.sorted()[latencies.count / 2]
        status.rttMs = active?.connection.clock.latestRTTMilliseconds
        status.bitrateMbps = Double(bytesReceived * 8) / 1_000_000
        status.activeLink = active?.connection.linkKind
        status.standbyLinks = paths.values.filter { $0.ready && $0.key != activeKey }.map(\.connection.linkKind).sorted { $0.preference < $1.preference }
        if let active, streamStart != nil {
            active.connection.sendJSON(.stats, StatsMessage(fps: status.fps, latencyMs: status.latencyMs, droppedFrames: 0))
        }
        if !stageSamples.isEmpty {
            let count = Double(stageSamples.count)
            log.debug(String(format: "presented %d | capture->receive %.1f ms | decode %.1f ms | decoded->presented %.1f ms | total p50 %.1f ms",
                             presentedCount,
                             stageSamples.map(\.network).reduce(0, +) / count,
                             stageSamples.map(\.decode).reduce(0, +) / count,
                             stageSamples.map(\.present).reduce(0, +) / count,
                             status.latencyMs ?? -1))
        }
        stageSamples.removeAll(keepingCapacity: true)
        presentedCount = 0
        latencies.removeAll(keepingCapacity: true)
        bytesReceived = 0

        // Leave full screen when no path came back for a few seconds.
        if let since = noPathSince, MonotonicClock.nanoseconds() - since > 4_000_000_000 {
            noPathSince = nil
            stopStream()
        }
        reconcile()
        publish()
    }

    private func publish() {
        status.hosts = hosts.values.map { host in
            DiscoveredHost(
                id: host.id,
                name: host.name,
                model: host.model,
                isPaired: trust.pairedPeer(deviceId: host.id) != nil,
                links: Array(Set(host.interfaces.values.map { LinkKind.classify($0) })).sorted { $0.preference < $1.preference }
            )
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if paused, case .failed = status.phase {} else if paused {
            status.phase = .paused
        } else if paths.isEmpty, streamStart == nil {
            status.phase = .searching
        }
        let snapshot = status
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.displayEngine(didUpdate: snapshot) }
        }
    }
}
