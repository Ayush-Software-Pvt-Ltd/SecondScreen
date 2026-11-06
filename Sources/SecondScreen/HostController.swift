import AppKit
import Observation
import SecondScreenKit
import SwiftUI

/// UI state and actions for the "share this Mac's screen" role.
@MainActor
@Observable
final class HostController: HostEngineDelegate {
    let settings: AppSettings
    private let engine: HostEngine
    private(set) var receivers: [ReceiverStatus] = []
    private(set) var listenerProblem: String?
    private(set) var hasScreenRecordingPermission = ScreenCapturer.hasPermission
    var onStateChange: (() -> Void)?

    @ObservationIgnored private var pairingPanels: [UUID: NSWindow] = [:]
    @ObservationIgnored private var approvalPanels: [String: NSWindow] = [:]
    @ObservationIgnored private var permissionWindow: NSWindow?
    @ObservationIgnored private var permissionTimer: Timer?
    @ObservationIgnored private var testPatternWindows: [UInt32: NSWindow] = [:]
    @ObservationIgnored private let log = AppLog("HostUI")

    init(identity: LocalIdentity, trust: TrustStore, settings: AppSettings) {
        self.settings = settings
        engine = HostEngine(identity: identity, trust: trust, preset: settings.quality, allowLocalConnections: settings.allowLocalConnections)
    }

    var isStreaming: Bool { receivers.contains { $0.phase == .streaming } }

    func start() {
        engine.delegate = self
        if settings.sharingEnabled { engine.start() }
        refreshPermission()
        if !hasScreenRecordingPermission {
            showPermissionWindow()
        }
    }

    func shutdown() {
        engine.stop()
    }

    func setSharing(_ enabled: Bool) {
        settings.sharingEnabled = enabled
        if enabled { engine.start() } else { engine.stop() }
        onStateChange?()
    }

    func setQuality(_ preset: QualityPreset) {
        settings.quality = preset
        engine.setPreset(preset)
    }

    func setAllowLocalConnections(_ allowed: Bool) {
        engine.setAllowLocalConnections(allowed)
    }

    func forget(deviceId: String) {
        engine.forget(deviceId: deviceId)
    }

    // MARK: - Screen Recording permission

    private func refreshPermission() {
        let granted = ScreenCapturer.hasPermission
        if granted != hasScreenRecordingPermission {
            hasScreenRecordingPermission = granted
            onStateChange?()
        }
    }

    func showPermissionWindow() {
        if let permissionWindow {
            permissionWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = PermissionView(
            onOpenSettings: {
                // The first request adds SecondScreen to the list in System Settings.
                if !CGRequestScreenCaptureAccess() {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            },
            onRelaunch: {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                configuration.arguments = Array(CommandLine.arguments.dropFirst())
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
            }
        )
        let window = PromptWindow.make(title: "Screen Recording Permission", content: view, floating: false)
        permissionWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshPermission()
                if self.hasScreenRecordingPermission {
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                    self.permissionWindow?.close()
                    self.permissionWindow = nil
                }
            }
        }
    }

    // MARK: - HostEngineDelegate

    func hostEngine(didUpdate receivers: [ReceiverStatus]) {
        self.receivers = receivers
        if receivers.contains(where: { $0.message == ScreenCaptureError.permissionDenied.description }) {
            refreshPermission()
            if !hasScreenRecordingPermission { showPermissionWindow() }
        }
        if LaunchOptions.current.testPattern { updateTestPatterns() }
        onStateChange?()
    }

    func hostEngine(showPairing prompt: PairingPrompt) {
        let view = PairingPromptView(prompt: prompt) { [weak self] accepted in
            self?.engine.respondToPairing(id: prompt.id, accepted: accepted)
            self?.pairingPanels.removeValue(forKey: prompt.id)?.close()
        }
        let panel = PromptWindow.make(title: "Pair Second Screen", content: view, floating: true)
        pairingPanels[prompt.id] = panel
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hostEngine(dismissPairing id: UUID, failure: String?) {
        pairingPanels.removeValue(forKey: id)?.close()
        if let failure {
            let alert = NSAlert()
            alert.messageText = "Pairing didn't complete"
            alert.informativeText = failure
            alert.alertStyle = .informational
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    func hostEngine(showApproval prompt: ApprovalPrompt) {
        guard approvalPanels[prompt.id] == nil else { return }
        let view = ApprovalPromptView(prompt: prompt) { [weak self] allowed in
            self?.engine.respondToApproval(id: prompt.id, deviceName: prompt.deviceName, allowed: allowed)
            self?.approvalPanels.removeValue(forKey: prompt.id)?.close()
        }
        let panel = PromptWindow.make(title: "New Second Screen", content: view, floating: true)
        approvalPanels[prompt.id] = panel
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func hostEngine(listenerProblem message: String?) {
        listenerProblem = message
        onStateChange?()
    }

    // MARK: - Test pattern (end-to-end tests)

    private func updateTestPatterns() {
        let ids = Set(receivers.compactMap(\.displayID))
        for (id, window) in testPatternWindows where !ids.contains(id) {
            window.close()
            testPatternWindows[id] = nil
        }
        for id in ids where testPatternWindows[id] == nil {
            guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }) else { continue }
            let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
            window.contentView = NSHostingView(rootView: TestPatternView())
            window.setFrame(screen.frame, display: true)
            window.level = .floating
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            testPatternWindows[id] = window
            log.info("Test pattern shown on display \(id)")
        }
    }
}
