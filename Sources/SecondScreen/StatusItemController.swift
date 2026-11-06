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
            popover.contentViewController = NSHostingController(rootView: HostPopoverView(controller: controller, openSettings: { [weak self] in
                self?.popover.performClose(nil)
                openSettings()
            }))
            controller.onStateChange = { [weak self] in self?.refreshIcon() }
        case .display(let controller):
            popover.contentViewController = NSHostingController(rootView: DisplayPopoverView(controller: controller, openSettings: { [weak self] in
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
            button.action = #selector(togglePopover)
        }
        refreshIcon()
    }

    func showPopover() {
        guard let button = statusItem.button, !popover.isShown else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc private func togglePopover() {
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
