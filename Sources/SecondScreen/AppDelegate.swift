import AppKit
import SecondScreenKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = AppSettings()
    private var identity: LocalIdentity?
    private var trust: TrustStore?
    private var hostController: HostController?
    private var displayController: DisplayController?
    private var statusItem: StatusItemController?
    private var rolePicker: NSWindow?
    private var settingsWindow: NSWindow?
    private let log = AppLog("App")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let profile = AppProfile.current
        FileLog.shared.configure(directory: profile.logsDirectory, fileName: "SecondScreen.log")
        log.info("SecondScreen \(DeviceInfo.appVersion) starting on \(DeviceInfo.modelIdentifier) [\(DeviceInfo.runningArchitecture)], macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\(profile.name.map { ", profile \($0)" } ?? "")")

        do {
            let identity = try LocalIdentity.loadOrCreate(profile: profile)
            self.identity = identity
            log.info("Device id \(identity.fingerprint)")
        } catch {
            showFatal("SecondScreen could not create its identity key: \(error.localizedDescription)")
            return
        }
        trust = TrustStore(profile: profile)

        if LaunchOptions.current.preview == "roles" {
            showRolePicker()
        } else if let role = settings.role {
            start(role)
        } else {
            showRolePicker()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showPreview() }
    }

    /// Development aid for reviewing UI states (`--preview <name>`).
    private func showPreview() {
        switch LaunchOptions.current.preview {
        case "popover": statusItem?.showPopover()
        case "settings": showSettings()
        case "permission": hostController?.showPermissionWindow()
        default: break
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        switch settings.role {
        case .display: displayController?.showHome()
        case .host: statusItem?.showPopover()
        case nil: showRolePicker()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        log.info("Quitting")
        hostController?.shutdown()
        displayController?.shutdown()
    }

    // MARK: - Roles

    private func start(_ role: AppRole) {
        guard let identity, let trust else { return }
        installMainMenu(role: role)
        switch role {
        case .host:
            NSApp.setActivationPolicy(.accessory)
            let controller = HostController(identity: identity, trust: trust, settings: settings)
            hostController = controller
            statusItem = StatusItemController(content: .host(controller), openSettings: { [weak self] in self?.showSettings() })
            controller.start()
        case .display:
            NSApp.setActivationPolicy(.regular)
            let controller = DisplayController(identity: identity, trust: trust, settings: settings)
            controller.openSettings = { [weak self] in self?.showSettings() }
            displayController = controller
            statusItem = StatusItemController(content: .display(controller), openSettings: { [weak self] in self?.showSettings() })
            controller.start()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showRolePicker() {
        if let rolePicker {
            rolePicker.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        NSApp.setActivationPolicy(.regular)
        installMainMenu(role: nil)
        let view = RolePickerView { [weak self] role in
            self?.choose(role)
        }
        let window = makeWindow(title: "Welcome to SecondScreen", content: view)
        rolePicker = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func choose(_ role: AppRole) {
        settings.role = role
        settings.enableLaunchAtLoginOnFirstRun()
        rolePicker?.close()
        rolePicker = nil
        start(role)
    }

    /// Switching roles restarts the app so every engine starts from a clean state.
    func changeRole() {
        settings.role = nil
        relaunch()
    }

    private func relaunch() {
        let url = Bundle.main.bundleURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = Array(CommandLine.arguments.dropFirst())
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: - Windows

    func showSettings() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let trust else { return }
        let view = SettingsView(
            settings: settings,
            trust: trust,
            role: settings.role ?? .host,
            onForget: { [weak self] id in
                self?.hostController?.forget(deviceId: id)
                self?.displayController?.forget(hostId: id)
            },
            onChangeRole: { [weak self] in self?.changeRole() },
            onLocalConnectionsChanged: { [weak self] allowed in self?.hostController?.setAllowLocalConnections(allowed) },
            onQualityChanged: { [weak self] preset in
                guard let self else { return }
                if let host = self.hostController { host.setQuality(preset) } else { self.settings.quality = preset }
            },
            onRevealLogs: {
                NSWorkspace.shared.activateFileViewerSelecting([FileLog.shared.currentFileURL ?? AppProfile.current.logsDirectory])
            }
        )
        let window = makeWindow(title: "SecondScreen Settings", content: view)
        window.isReleasedWhenClosed = false
        settingsWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow<Content: View>(title: String, content: Content) -> NSWindow {
        let hosting = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        return window
    }

    private func showFatal(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "SecondScreen can't start"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func installMainMenu(role: AppRole?) {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About SecondScreen", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        if role != nil {
            let settingsItem = appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
            settingsItem.target = self
            appMenu.addItem(.separator())
        }
        appMenu.addItem(withTitle: "Hide SecondScreen", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit SecondScreen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettingsFromMenu() {
        showSettings()
    }
}
