import AppKit
import IOKit.pwr_mgt
import Observation
import SecondScreenKit
import SwiftUI

/// UI state and actions for the "be a second screen" role.
@MainActor
@Observable
final class DisplayController: DisplayEngineDelegate {
    let settings: AppSettings
    private let engine: DisplayEngine
    private(set) var status = DisplayStatus()
    private(set) var pairingCode: String?
    private(set) var pairingHostName: String?
    private(set) var pairingAwaitingPeer = false
    private(set) var pairingError: String?
    var onStateChange: (() -> Void)?
    @ObservationIgnored var openSettings: (() -> Void)?

    @ObservationIgnored private var homeWindow: NSWindow?
    @ObservationIgnored private var streamWindow: StreamWindowController?
    @ObservationIgnored private var renderer: MetalRenderer?
    @ObservationIgnored private let modeLock = DisplayModeLock()
    @ObservationIgnored private var sleepAssertion: IOPMAssertionID = 0
    @ObservationIgnored private var dumpTimer: Timer?
    @ObservationIgnored private let options = LaunchOptions.current
    @ObservationIgnored private let log = AppLog("DisplayUI")

    init(identity: LocalIdentity, trust: TrustStore, settings: AppSettings) {
        self.settings = settings
        engine = DisplayEngine(identity: identity, trust: trust, displayInfo: PanelInfo.current().displayInfo())
    }

    var isStreaming: Bool { streamWindow != nil }

    func start() {
        engine.delegate = self
        engine.start()
        showHome()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        }
        if let directory = options.frameDumpDirectory {
            startFrameDumps(to: URL(fileURLWithPath: directory))
        }
    }

    func shutdown() {
        engine.stop()
        modeLock.release()
        allowSleep()
    }

    // MARK: - Actions

    func connect(_ host: DiscoveredHost) {
        pairingError = nil
        engine.connect(hostId: host.id)
    }

    func pause() {
        engine.pause()
    }

    func resume() {
        pairingError = nil
        engine.resume()
    }

    func forget(hostId: String) {
        engine.forget(hostId: hostId)
    }

    func respondToPairing(_ accepted: Bool) {
        if accepted {
            pairingAwaitingPeer = true
        } else {
            pairingCode = nil
        }
        engine.respondToPairing(accepted: accepted)
    }

    func showHome() {
        if let homeWindow {
            if !isStreaming { homeWindow.makeKeyAndOrderFront(nil) }
            return
        }
        let view = DisplayHomeView(controller: self)
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = "SecondScreen"
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("SecondScreenHome")
        homeWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - DisplayEngineDelegate

    func displayEngine(didUpdate status: DisplayStatus) {
        self.status = status
        streamWindow?.update(status: status)
        onStateChange?()
    }

    func displayEngine(streamDidStart stream: StreamStartMessage) {
        pairingCode = nil
        pairingAwaitingPeer = false
        if streamWindow == nil {
            let panel = PanelInfo.current(screen: homeWindow?.screen ?? NSScreen.main)
            let fullScreen = !options.windowed
            if fullScreen, settings.pixelPerfect {
                modeLock.engage(panel)
            }
            let controller = StreamWindowController(fullScreen: fullScreen, screen: homeWindow?.screen ?? NSScreen.main)
            controller.onDisconnect = { [weak self] in self?.pause() }
            controller.onShowSettings = { [weak self] in self?.openSettings?() }
            guard let renderer = MetalRenderer(layer: controller.streamView.metalLayer) else {
                log.error("Metal is not available")
                return
            }
            controller.streamView.onDrawableSizeChange = { [weak renderer] _ in renderer?.redraw() }
            self.renderer = renderer
            engine.renderer = renderer
            streamWindow = controller
            controller.update(status: status)
            controller.showWindow(nil)
            homeWindow?.orderOut(nil)
            preventSleep()
        }
        if options.windowed {
            streamWindow?.setStreamSize(width: stream.width, height: stream.height)
        }
        onStateChange?()
    }

    func displayEngineStreamDidStop() {
        guard let streamWindow else { return }
        engine.renderer = nil
        renderer?.stop()
        renderer = nil
        streamWindow.close()
        self.streamWindow = nil
        modeLock.release()
        allowSleep()
        showHome()
        homeWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        onStateChange?()
    }

    func displayEngine(showPairingCode code: String, hostName: String) {
        pairingCode = code
        pairingHostName = hostName
        pairingAwaitingPeer = false
        pairingError = nil
        showHome()
        homeWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func displayEngine(pairingFinished success: Bool, message: String?) {
        pairingCode = nil
        pairingAwaitingPeer = false
        pairingError = success ? nil : message
    }

    // MARK: - Helpers

    private func screenParametersChanged() {
        streamWindow?.fitToScreen()
        let info = PanelInfo.current(screen: streamWindow?.window?.screen ?? homeWindow?.screen ?? NSScreen.main).displayInfo()
        engine.updateDisplayInfo(info)
    }

    private func preventSleep() {
        guard sleepAssertion == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "SecondScreen is showing another Mac's screen" as CFString,
            &sleepAssertion
        )
    }

    private func allowSleep() {
        guard sleepAssertion != 0 else { return }
        IOPMAssertionRelease(sleepAssertion)
        sleepAssertion = 0
    }

    /// Development aid: periodically writes the shown frame and the status, for automated end-to-end checks.
    private func startFrameDumps(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dumpTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let renderer = self.renderer {
                    _ = renderer.writeLastFrame(to: directory.appendingPathComponent("frame.png"))
                }
                let status = self.status
                let summary: [String: Any] = [
                    "phase": "\(status.phase)",
                    "fps": status.fps,
                    "latencyMs": status.latencyMs ?? -1,
                    "rttMs": status.rttMs ?? -1,
                    "bitrateMbps": status.bitrateMbps,
                    "activeLink": status.activeLink?.rawValue ?? "",
                    "standbyLinks": status.standbyLinks.map(\.rawValue),
                    "stream": "\(status.streamWidth ?? 0)x\(status.streamHeight ?? 0)",
                    "codec": status.codec?.rawValue ?? "",
                    "hosts": status.hosts.map { "\($0.name) paired=\($0.isPaired)" },
                    "problem": status.problem ?? "",
                ]
                if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: directory.appendingPathComponent("status.json"), options: .atomic)
                }
            }
        }
    }
}
