import AppKit
import SecondScreenKit
import SwiftUI

/// The menu bar icon and its popover.
@MainActor
final class StatusItemController: NSObject {
    enum Content {
        case host(HostController)
        case display(DisplayController)
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let content: Content

    init(content: Content, openSettings: @escaping () -> Void) {
        self.content = content
        super.init()
        popover.behavior = .transient
        popover.animates = true
        switch content {
        case .host(let controller):
            popover.contentViewController = Self.hosting(HostPopoverView(controller: controller, openSettings: { [weak self] in
                self?.popover.performClose(nil)
                openSettings()
            }))
            controller.onStateChange = { [weak self] in self?.refreshIcon() }
        case .display(let controller):
            popover.contentViewController = Self.hosting(DisplayPopoverView(controller: controller, openSettings: { [weak self] in
                self?.popover.performClose(nil)
                openSettings()
            }, showHome: { [weak self] in
                self?.popover.performClose(nil)
                controller.showHome()
                NSApp.activate(ignoringOtherApps: true)
            }))
            controller.onStateChange = { [weak self] in self?.refreshIcon() }
        }
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(buttonClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        contextMenu.addItem(withTitle: "Settings…", action: #selector(settingsChosen), keyEquivalent: ",").target = self
        contextMenu.addItem(.separator())
        contextMenu.addItem(withTitle: "Quit SecondScreen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        self.openSettings = openSettings
        refreshIcon()
    }

    private let contextMenu = NSMenu()
    private var openSettings: () -> Void = {}

    /// Left click toggles the popover; right click (or Control-click) shows the usual Settings and Quit menu.
    @objc private func buttonClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            popover.performClose(nil)
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePopover()
        }
    }

    @objc private func settingsChosen() {
        openSettings()
    }

    /// The popover must learn its size from the SwiftUI content through `preferredContentSize`.
    /// Otherwise the hosting view resizes the popover window itself, keeping its bottom edge fixed,
    /// which pushes the top of the popover (header and sharing switch) up behind the menu bar.
    private static func hosting<V: View>(_ view: V) -> NSHostingController<V> {
        let controller = NSHostingController(rootView: view)
        controller.sizingOptions = [.preferredContentSize]
        return controller
    }

    func showPopover() {
        guard let button = statusItem.button, !popover.isShown else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            showPopover()
        }
    }

    private func refreshIcon() {
        let active: Bool
        let description: String
        switch content {
        case .host(let controller):
            active = controller.isStreaming
            description = active ? "SecondScreen: sharing" : (controller.settings.sharingEnabled ? "SecondScreen: ready" : "SecondScreen: off")
        case .display(let controller):
            active = controller.isStreaming
            description = active ? "SecondScreen: showing another Mac" : "SecondScreen"
        }
        let image = NSImage(systemSymbolName: active ? "display.2" : "rectangle.on.rectangle", accessibilityDescription: description)
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = description
    }
}
