import Foundation
import Network

public struct PairingPrompt: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let peerName: String
    public let peerModel: String
    public let code: String
}

public struct ApprovalPrompt: Identifiable, Sendable, Equatable {
    public enum Kind: Sendable {
        case usb
        case local
    }

    /// The key the decision is remembered under.
    public let id: String
    public let deviceName: String
    public let kind: Kind
}

@MainActor
public protocol HostEngineDelegate: AnyObject {
    func hostEngine(didUpdate receivers: [ReceiverStatus])
    func hostEngine(showPairing prompt: PairingPrompt)
    func hostEngine(dismissPairing id: UUID, failure: String?)
    func hostEngine(showApproval prompt: ApprovalPrompt)
    func hostEngine(listenerProblem message: String?)
    func hostEngine(audioProblem message: String?)
    /// The user stopped sharing with macOS's screen-recording indicator in the menu bar.
    func hostEngineSharingStoppedFromMenuBar()
}

/// The "share this Mac's screen" side: accepts receivers over the network (Noise-encrypted, paired) and over
/// USB (Android accessory, approved once), and runs one ReceiverSession per receiving device.
public final class HostEngine: @unchecked Sendable {
    public let queue = DispatchQueue(label: "app.secondscreen.host", qos: .userInteractive)
    @MainActor public weak var delegate: HostEngineDelegate?

    private let identity: LocalIdentity
    private let trust: TrustStore
    private let options: LaunchOptions
    private let log = AppLog("Host")
    private let usb: USBAccessoryManager

    // Queue-confined state.
    private var running = false
    private var listener: NWListener?
    private var localListener: NWListener?
    private var allowLocalConnections: Bool
    private var preset: QualityPreset
    private var pending: [UUID: PendingPeer] = [:]
    private var sessions: [String: ReceiverSession] = [:]
    private var statuses: [String: ReceiverStatus] = [:]
    /// Keeps macOS from App-Napping this background (menu bar) process while it streams.
    private var streamingActivity: NSObjectProtocol?
    /// The receiver that should play this Mac's sound whenever it is connected.
    private var soundDeviceId: String?
    private var audioCapture: SystemAudioCapture?
    private weak var audioTarget: ReceiverSession?
    private var audioRetryAt: UInt64 = 0

    private final class PendingPeer: @unchecked Sendable {
        enum Kind {
            case network
            case usb(USBAndroidDevice)
            case local
        }

        let connection: MessageConnection
        let kind: Kind
        var hello: HelloMessage?
        var pairing: PairingSession?
        var pairingPromptId: UUID?
        var approvalKey: String?
        var timeout: DispatchSourceTimer?

        init(connection: MessageConnection, kind: Kind) {
            self.connection = connection
            self.kind = kind
        }
    }

    public init(identity: LocalIdentity, trust: TrustStore, preset: QualityPreset, allowLocalConnections: Bool, options: LaunchOptions = .current) {
        self.identity = identity
        self.trust = trust
        self.preset = preset
        self.allowLocalConnections = allowLocalConnections || options.localTCP
        self.options = options
        self.usb = USBAccessoryManager(hostSerial: identity.fingerprint)
    }

    // MARK: - Public API (any thread)

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            startListener()
            if allowLocalConnections { startLocalListener() }
            usb.decide = { [weak self] device in self?.decideUSB(device) ?? .deny }
            usb.onAccessory = { [weak self] stream, device in
                guard let self else { return }
                self.queue.async { self.adoptUSB(stream, device: device) }
            }
            usb.start()
            log.info("Sharing started (device \(Fingerprint.short(identity.fingerprint)))")
        }
    }

    public func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            listener?.cancel()
            listener = nil
            localListener?.cancel()
            localListener = nil
            usb.stop()
            for peer in pending.values { peer.connection.close() }
            pending.removeAll()
            for session in sessions.values { session.end() }
            sessions.removeAll()
            statuses.removeAll()
            publishStatuses()
            log.info("Sharing stopped")
        }
    }

    public func setPreset(_ newPreset: QualityPreset) {
        queue.async { [self] in
            preset = newPreset
            for session in sessions.values { session.preset = newPreset }
        }
    }

    /// Moves this Mac's sound to the receiver with this device id while it is connected (nil: keep sound on the Mac).
    /// Only one receiver plays sound at a time.
    public func setSoundDevice(_ deviceId: String?) {
        queue.async { [self] in
            guard soundDeviceId != deviceId else { return }
            soundDeviceId = deviceId
            audioRetryAt = 0
            publishStatuses()
        }
    }

    public func setAllowLocalConnections(_ allowed: Bool) {
        queue.async { [self] in
            allowLocalConnections = allowed || options.localTCP
            guard running else { return }
            if allowLocalConnections, localListener == nil {
                startLocalListener()
            } else if !allowLocalConnections {
                localListener?.cancel()
                localListener = nil
            }
        }
    }

    public func respondToPairing(id: UUID, accepted: Bool) {
        queue.async { [self] in
            guard let peer = pending.values.first(where: { $0.pairingPromptId == id }), let pairing = peer.pairing else { return }
            process(pairing.userResponded(accepted: accepted), for: peer)
        }
    }

    public func respondToApproval(id key: String, deviceName: String, allowed: Bool) {
        trust.setApproval(DeviceApproval(deviceId: key, name: deviceName, allowed: allowed))
        if key.hasPrefix("usb:") {
            usb.resolve(key: key, allowed: allowed)
            return
        }
        queue.async { [self] in
            for peer in pending.values where peer.approvalKey == key {
                if allowed {
                    admit(peer)
                } else {
                    reject(peer, reason: "The Mac did not allow this device.")
                }
            }
        }
    }

    /// Forgets a paired Mac or an approved tablet and disconnects it.
    public func forget(deviceId: String) {
        trust.removePaired(deviceId: deviceId)
        trust.removeApproval(deviceId: deviceId)
        queue.async { [self] in
            sessions[deviceId]?.end()
        }
    }

    // MARK: - Listeners

    private func startListener() {
        do {
            let listener: NWListener
            if let port = options.port, let fixed = NWEndpoint.Port(rawValue: port) {
                let parameters = TCPStream.makeParameters()
                parameters.allowLocalEndpointReuse = true
                listener = try NWListener(using: parameters, on: fixed)
            } else {
                listener = try NWListener(using: TCPStream.makeParameters())
            }
            listener.service = NWListener.Service(
                name: DeviceInfo.computerName,
                type: WireProtocol.bonjourServiceType,
                domain: nil,
                txtRecord: NWTXTRecord(["id": identity.fingerprint, "v": "\(WireProtocol.version)", "model": DeviceInfo.modelIdentifier])
            )
            listener.newConnectionHandler = { [weak self] connection in
                self?.acceptNetwork(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                self?.listenerStateChanged(state, local: false)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log.error("Could not start the network listener: \(error)")
            scheduleListenerRestart(local: false)
        }
    }

    private func startLocalListener() {
        do {
            let parameters = TCPStream.makeParameters()
            parameters.requiredInterfaceType = .loopback
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: WireProtocol.localTCPPort)!)
            listener.newConnectionHandler = { [weak self] connection in
                self?.acceptLocal(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                self?.listenerStateChanged(state, local: true)
            }
            listener.start(queue: queue)
            localListener = listener
        } catch {
            log.error("Could not start the local listener: \(error)")
        }
    }

    private func listenerStateChanged(_ state: NWListener.State, local: Bool) {
        switch state {
        case .ready:
            let port = (local ? localListener : listener)?.port?.rawValue ?? 0
            log.info("\(local ? "Local developer" : "Network") listener ready on port \(port)")
            if !local { notifyListenerProblem(nil) }
        case .failed(let error):
            log.error("\(local ? "Local" : "Network") listener failed: \(error)")
            if local {
                localListener = nil
            } else {
                listener = nil
                notifyListenerProblem("Other Macs can't find this Mac right now (\(error.localizedDescription)). Retrying…")
            }
            scheduleListenerRestart(local: local)
        case .waiting(let error):
            log.warning("Listener waiting: \(error)")
            if !local, case .dns = error {
                notifyListenerProblem("Allow SecondScreen to find devices on your local network in System Settings > Privacy & Security > Local Network.")
            }
        default:
            break
        }
    }

    private func scheduleListenerRestart(local: Bool) {
        queue.asyncAfter(deadline: .now() + 3) { [self] in
            guard running else { return }
            if local {
                if allowLocalConnections, localListener == nil { startLocalListener() }
            } else if listener == nil {
                startListener()
            }
        }
    }

    // MARK: - Connections

    private func acceptNetwork(_ connection: NWConnection) {
        guard running else { connection.cancel(); return }
        let stream = SecureStream(inner: TCPStream(accepted: connection), role: .responder, identity: identity)
        register(MessageConnection(stream: stream, queue: queue), kind: .network)
    }

    private func acceptLocal(_ connection: NWConnection) {
        guard running, allowLocalConnections else { connection.cancel(); return }
        register(MessageConnection(stream: TCPStream(accepted: connection), queue: queue), kind: .local)
    }

    private func adoptUSB(_ stream: USBAccessoryStream, device: USBAndroidDevice) {
        guard running else { stream.close(); return }
        register(MessageConnection(stream: stream, queue: queue), kind: .usb(device))
    }

    private var hostHello: HelloMessage {
        HelloMessage(
            appVersion: DeviceInfo.appVersion,
            deviceId: identity.fingerprint,
            name: DeviceInfo.computerName,
            model: DeviceInfo.modelIdentifier,
            platform: "macos",
            role: .host
        )
    }

    /// Android connections are unencrypted byte streams that the tablet may reopen at any time: lead with the
    /// sync marker so the tablet can find the start of our HELLO.
    private func greetAndroid(_ connection: MessageConnection, replyTo session: String? = nil) {
        var hello = hostHello
        hello.replyTo = session
        // Over the trusted cable, share our key so the tablet recognizes this Mac on Wi-Fi without a pairing code.
        hello.publicKey = identity.publicKey.base64EncodedString()
        connection.sendRaw(WireProtocol.syncMarker)
        connection.sendJSON(.hello, hello)
    }

    /// An approved tablet on USB is physically connected to this Mac, so the key it presents there can be trusted:
    /// pairing it this way lets the same tablet connect over Wi-Fi without a code (out-of-band pairing).
    private func rememberKeyFromCable(_ hello: HelloMessage) {
        guard let encoded = hello.publicKey, let key = Data(base64Encoded: encoded), key.count == 32,
              Fingerprint.deviceId(for: key) == hello.deviceId else { return }
        let existing = trust.pairedPeer(publicKey: key)
        if existing?.name != hello.name || existing?.platform != hello.platform {
            trust.addPaired(PairedPeer(publicKey: key, name: hello.name, role: .display, platform: hello.platform))
            log.info("Paired with \(hello.name) over USB; it can now also connect over Wi-Fi")
        }
    }

    private func greetUntilAnswered(_ peer: PendingPeer) {
        guard pending[peer.connection.id] === peer, peer.hello == nil else { return }
        greetAndroid(peer.connection)
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.greetUntilAnswered(peer)
        }
    }

    private func register(_ connection: MessageConnection, kind: PendingPeer.Kind) {
        let peer = PendingPeer(connection: connection, kind: kind)
        pending[connection.id] = peer
        switch kind {
        case .usb, .local:
            // Android: greet with the sync marker, and repeat until the tablet answers. The tablet may still be
            // reading the tail of an earlier connection, or may only open the accessory a little later.
            connection.waitsForPeer = true
            connection.onReady = { [weak self, weak peer] in
                guard let self, let peer else { return }
                self.greetUntilAnswered(peer)
            }
        case .network:
            connection.onReady = { [weak self, weak connection] in
                guard let self, let connection else { return }
                connection.sendJSON(.hello, self.hostHello)
            }
        }
        connection.onMessage = { [weak self, weak peer] message in
            guard let self, let peer else { return }
            self.handlePending(message, peer: peer)
        }
        connection.onClose = { [weak self, weak peer] error in
            guard let self, let peer else { return }
            self.pendingClosed(peer, error: error)
        }
        // Unadmitted connections may not linger (pairing has its own, longer window).
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 180)
        timer.setEventHandler { [weak self, weak peer] in
            guard let self, let peer, self.pending[peer.connection.id] != nil else { return }
            self.reject(peer, reason: "Timed out waiting for confirmation.")
        }
        timer.resume()
        peer.timeout = timer
        connection.start()
    }

    private func pendingClosed(_ peer: PendingPeer, error: Error?) {
        pending.removeValue(forKey: peer.connection.id)
        peer.timeout?.cancel()
        if let promptId = peer.pairingPromptId {
            dismissPairingPrompt(promptId, failure: "The other Mac disconnected.")
        }
        if error != nil {
            log.debug("Connection closed before admission: \(String(describing: error))")
        }
        publishStatuses()
    }

    private func handlePending(_ message: WireMessage, peer: PendingPeer) {
        do {
            switch message.type {
            case .hello:
                try received(hello: try JSONCoding.decode(HelloMessage.self, from: message.payload), peer: peer)
            case .pair:
                guard let pairing = peer.pairing else { return }
                process(pairing.handle(try JSONCoding.decode(PairMessage.self, from: message.payload)), for: peer)
            case .bye:
                peer.connection.close()
            default:
                break // display info etc. is resent after admission
            }
        } catch {
            log.warning("Rejecting connection: \(error)")
            reject(peer, reason: "\(error)")
        }
    }

    private func received(hello: HelloMessage, peer: PendingPeer) throws {
        guard peer.hello == nil else { return }
        guard hello.protocolVersion == WireProtocol.version else { throw WireError.unsupportedVersion(hello.protocolVersion) }
        guard hello.role == .display else { throw StreamError.protocolViolation("peer is not a display") }
        peer.hello = hello
        log.info("Hello from \(hello.name) (\(hello.platform) \(hello.model)) over \(peer.connection.linkKind.displayName)")

        switch peer.kind {
        case .network:
            guard let auth = peer.connection.authentication, auth.remoteDeviceId == hello.deviceId else {
                throw StreamError.protocolViolation("device identity does not match its key")
            }
            if trust.pairedPeer(publicKey: auth.remoteStaticKey) != nil {
                admit(peer)
            } else {
                peer.connection.sendJSON(.sessionState, SessionStateMessage(state: .pairing))
                peer.pairing = PairingSession(role: .host, handshakeHash: auth.handshakeHash)
                publishStatuses()
            }
        case .usb(let device):
            // Remember the tablet under the name its owner gave it rather than its USB model string.
            if let approval = trust.approval(deviceId: device.key), approval.name != hello.name {
                trust.setApproval(DeviceApproval(deviceId: device.key, name: hello.name, allowed: approval.allowed, decidedAt: approval.decidedAt))
            }
            rememberKeyFromCable(hello)
            admit(peer)
        case .local:
            let key = "local:\(hello.deviceId)"
            peer.approvalKey = key
            if let approval = trust.approval(deviceId: key) {
                if approval.allowed { admit(peer) } else { reject(peer, reason: "The Mac did not allow this device.") }
            } else if options.autoAccept {
                trust.setApproval(DeviceApproval(deviceId: key, name: hello.name, allowed: true))
                admit(peer)
            } else {
                peer.connection.sendJSON(.sessionState, SessionStateMessage(state: .awaitingApproval))
                showApproval(ApprovalPrompt(id: key, deviceName: hello.name, kind: .local))
                publishStatuses()
            }
        }
    }

    private func process(_ events: [PairingSession.Event], for peer: PendingPeer) {
        for event in events {
            switch event {
            case .send(let message):
                peer.connection.sendJSON(.pair, message)
            case .showCode(let code):
                guard let hello = peer.hello else { continue }
                if options.autoAccept, let pairing = peer.pairing {
                    process(pairing.userResponded(accepted: true), for: peer)
                } else {
                    let prompt = PairingPrompt(id: UUID(), peerName: hello.name, peerModel: hello.model, code: code)
                    peer.pairingPromptId = prompt.id
                    showPairing(prompt)
                }
            case .paired:
                guard let hello = peer.hello, let auth = peer.connection.authentication else { continue }
                trust.addPaired(PairedPeer(publicKey: auth.remoteStaticKey, name: hello.name, role: .display, platform: hello.platform))
                log.info("Paired with \(hello.name)")
                if let promptId = peer.pairingPromptId { dismissPairingPrompt(promptId, failure: nil) }
                peer.pairingPromptId = nil
                admit(peer)
                // Other paths from the same display that were waiting can come in now.
                for other in pending.values where other !== peer && other.hello?.deviceId == hello.deviceId && other.pairing?.code == nil {
                    admit(other)
                }
            case .failed(let reason):
                log.warning("Pairing failed: \(reason)")
                if let promptId = peer.pairingPromptId { dismissPairingPrompt(promptId, failure: reason) }
                peer.pairingPromptId = nil
                reject(peer, reason: reason)
            }
        }
    }

    private func admit(_ peer: PendingPeer) {
        guard let hello = peer.hello, pending.removeValue(forKey: peer.connection.id) != nil else { return }
        peer.timeout?.cancel()
        peer.connection.sendJSON(.sessionState, SessionStateMessage(state: .ready))
        let session = sessions[hello.deviceId] ?? makeSession(hello: hello)
        session.attach(peer.connection, hello: hello)
    }

    private func reject(_ peer: PendingPeer, reason: String) {
        pending.removeValue(forKey: peer.connection.id)
        peer.timeout?.cancel()
        peer.connection.sendJSON(.sessionState, SessionStateMessage(state: .denied, message: reason))
        let connection = peer.connection
        // Let the message flush before closing.
        queue.asyncAfter(deadline: .now() + 0.5) { connection.close() }
        publishStatuses()
    }

    private func makeSession(hello: HelloMessage) -> ReceiverSession {
        let session = ReceiverSession(hello: hello, queue: queue, preset: preset)
        session.onPeerRestarted = { [weak self] connection, tabletSession in
            // The tablet started a new session on this connection: answer it (echoing its session token so it knows
            // this is a reply, not a host restart); it then resends display info and activation.
            guard let self else { return }
            self.greetAndroid(connection, replyTo: tabletSession)
            connection.sendJSON(.sessionState, SessionStateMessage(state: .ready))
        }
        session.onStatusChange = { [weak self] status in
            self?.statuses[status.id] = status
            self?.publishStatuses()
        }
        session.onStoppedByUser = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.delegate?.hostEngineSharingStoppedFromMenuBar() }
            }
        }
        session.onEnded = { [weak self] session in
            self?.sessions.removeValue(forKey: session.deviceId)
            self?.statuses.removeValue(forKey: session.deviceId)
            self?.publishStatuses()
        }
        sessions[hello.deviceId] = session
        return session
    }

    // MARK: - USB decisions

    /// Called on the USB queue.
    private func decideUSB(_ device: USBAndroidDevice) -> USBAccessoryManager.Decision {
        if let approval = trust.approval(deviceId: device.key) {
            return approval.allowed ? .allow : .deny
        }
        if options.autoAccept {
            trust.setApproval(DeviceApproval(deviceId: device.key, name: device.name, allowed: true))
            return .allow
        }
        showApproval(ApprovalPrompt(id: device.key, deviceName: device.name, kind: .usb))
        return .ask
    }

    // MARK: - UI notifications

    private func updateStreamingActivity() {
        let streaming = !sessions.isEmpty
        if streaming, streamingActivity == nil {
            streamingActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "Streaming a virtual display to a second screen"
            )
        } else if !streaming, let activity = streamingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            streamingActivity = nil
        }
    }

    // MARK: - Sound

    /// Captures system sound exactly while the chosen receiver can play it. When the receiver drops off, capture stops
    /// and macOS plays the sound on this Mac again; it moves back when the receiver reconnects.
    private func reconcileAudio() {
        var target = running ? soundDeviceId.flatMap { sessions[$0] } : nil
        if target?.canPlayAudio != true { target = nil }
        if target != nil, audioCapture == nil, MonotonicClock.nanoseconds() < audioRetryAt { target = nil }

        if let current = audioTarget, current !== target {
            current.stopAudio()
            statuses[current.deviceId] = current.status
        }
        audioTarget = target
        guard let target else {
            audioCapture?.stop()
            audioCapture = nil
            return
        }
        if audioCapture == nil {
            let capture = SystemAudioCapture(onlyProcess: options.audioTapProcess, onAudio: { [weak self] audio in
                guard let self else { return }
                self.queue.async { self.audioTarget?.sendAudio(audio) }
            }, onFailure: { [weak self] error in
                guard let self else { return }
                self.queue.async { self.audioCaptureFailed(error) }
            })
            audioCapture = capture
            capture.start()
            notifyAudioProblem(nil)
        }
        if !target.isSendingAudio {
            target.startAudio()
            statuses[target.deviceId] = target.status
        }
    }

    private func audioCaptureFailed(_ error: Error) {
        audioCapture = nil
        audioRetryAt = MonotonicClock.nanoseconds() + 10_000_000_000
        notifyAudioProblem("\(error)")
        publishStatuses()
    }

    private func publishStatuses() {
        updateStreamingActivity()
        reconcileAudio()
        var all = statuses
        for peer in pending.values {
            guard let hello = peer.hello, all[hello.deviceId] == nil else { continue }
            let phase: ReceiverStatus.Phase = peer.pairing != nil ? .pairing : (peer.approvalKey != nil ? .awaitingApproval : .connecting)
            var status = ReceiverStatus(id: hello.deviceId, name: hello.name, platform: hello.platform, model: hello.model, phase: phase)
            status.link = peer.connection.linkKind
            all[hello.deviceId] = status
        }
        let snapshot = all.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(didUpdate: snapshot) }
        }
    }

    private func showPairing(_ prompt: PairingPrompt) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(showPairing: prompt) }
        }
    }

    private func dismissPairingPrompt(_ id: UUID, failure: String?) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(dismissPairing: id, failure: failure) }
        }
    }

    private func showApproval(_ prompt: ApprovalPrompt) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(showApproval: prompt) }
        }
    }

    private func notifyAudioProblem(_ message: String?) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(audioProblem: message) }
        }
    }

    private func notifyListenerProblem(_ message: String?) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.delegate?.hostEngine(listenerProblem: message) }
        }
    }
}
