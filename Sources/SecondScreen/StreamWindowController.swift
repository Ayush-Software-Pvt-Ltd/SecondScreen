import AppKit
import Observation
import SecondScreenKit
import SwiftUI

/// Borderless windows cannot become key by default; the stream window must, to receive Cmd+Q and mouse moves.
final class StreamWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Reports mouse movement anywhere over the window.
final class TrackingContainerView: NSView {
    var onMouseMoved: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?()
    }

    override func mouseEntered(with event: NSEvent) {
        onMouseMoved?()
    }
}

@MainActor
@Observable
final class StreamHUDModel {
    var status = DisplayStatus()
    var visible = false
}

@MainActor
final class StreamWindowController: NSWindowController, NSWindowDelegate {
    let streamView = StreamView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800))
    var onDisconnect: (() -> Void)?
    var onShowSettings: (() -> Void)?

    private let fullScreen: Bool
    private let hudModel = StreamHUDModel()
    private var hideTimer: Timer?

    init(fullScreen: Bool, screen: NSScreen?) {
        self.fullScreen = fullScreen
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens[0]
        let window: NSWindow
        if fullScreen {
            window = StreamWindow(contentRect: targetScreen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: targetScreen)
            window.collectionBehavior = [.fullScreenNone, .managed]
            window.hasShadow = false
        } else {
            let size = NSSize(width: 1200, height: 750)
            let origin = NSPoint(x: targetScreen.visibleFrame.midX - size.width / 2, y: targetScreen.visibleFrame.midY - size.height / 2)
            window = StreamWindow(contentRect: NSRect(origin: origin, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false, screen: targetScreen)
            window.title = "SecondScreen"
        }
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true

        let container = TrackingContainerView(frame: NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        streamView.frame = container.bounds
        streamView.autoresizingMask = [.width, .height]
        container.addSubview(streamView)
        window.contentView = container

        super.init(window: window)
        window.delegate = self

        let hud = NSHostingView(rootView: StreamHUDView(
            model: hudModel,
            onDisconnect: { [weak self] in self?.onDisconnect?() },
            onSettings: { [weak self] in self?.onShowSettings?() }
        ))
        hud.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hud)
        NSLayoutConstraint.activate([
            hud.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            hud.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
        ])
        container.onMouseMoved = { [weak self] in self?.revealHUD() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func showWindow(_ sender: Any?) {
        fitToScreen()
        window?.makeKeyAndOrderFront(sender)
        NSApp.activate(ignoringOtherApps: true)
        applyPresentationOptions()
        if fullScreen { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    override func close() {
        hideTimer?.invalidate()
        if fullScreen { NSApp.presentationOptions = [] }
        super.close()
    }

    func update(status: DisplayStatus) {
        hudModel.status = status
    }

    /// Keeps a full-screen window exactly covering its screen (also after the display mode changed).
    func fitToScreen() {
        guard fullScreen, let window, let screen = window.screen ?? NSScreen.main else { return }
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true)
        }
    }

    /// Windowed mode: match the stream's aspect ratio.
    func setStreamSize(width: Int, height: Int) {
        guard !fullScreen, let window, let screen = window.screen, width > 0, height > 0 else { return }
        window.contentAspectRatio = NSSize(width: width, height: height)
        let limit = NSSize(width: screen.visibleFrame.width * 0.7, height: screen.visibleFrame.height * 0.7)
        let scale = min(limit.width / CGFloat(width), limit.height / CGFloat(height))
        window.setContentSize(NSSize(width: (CGFloat(width) * scale).rounded(), height: (CGFloat(height) * scale).rounded()))
    }

    private func applyPresentationOptions() {
        guard fullScreen else { return }
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
    }

    private func revealHUD() {
        if !hudModel.visible {
            withAnimation(.easeOut(duration: 0.18)) { hudModel.visible = true }
        }
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                withAnimation(.easeIn(duration: 0.3)) { self.hudModel.visible = false }
                if self.fullScreen { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        applyPresentationOptions()
    }

    func windowDidResignKey(_ notification: Notification) {
        if fullScreen { NSApp.presentationOptions = [] }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onDisconnect?()
        return false
    }
}

enum PromptWindow {
    /// A compact titled window hosting SwiftUI content; floating windows stay above other apps.
    @MainActor
    static func make<Content: View>(title: String, content: Content, floating: Bool) -> NSWindow {
        let hosting = NSHostingController(rootView: content)
        let window = NSPanel(contentViewController: hosting)
        window.title = title
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        if floating { window.level = .floating }
        return window
    }
}
