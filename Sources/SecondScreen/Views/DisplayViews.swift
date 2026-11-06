import SecondScreenKit
import SwiftUI

/// The receiver's main window while it is not showing a stream.
struct DisplayHomeView: View {
    let controller: DisplayController

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                AppGlyph(size: 64)
                Text("SecondScreen")
                    .font(.title.weight(.bold))
                    .padding(.top, 14)
                statusLine
                    .padding(.top, 8)
            }
            .padding(.top, 34)

            Group {
                if let code = controller.pairingCode {
                    pairingCard(code: code)
                } else {
                    hostsCard
                }
            }
            .padding(.top, 24)
            .padding(.horizontal, 28)

            if let problem = controller.pairingError ?? controller.status.problem {
                if problem.contains("Local Network") {
                    NoticeRow(symbol: "wifi.exclamationmark", text: "SecondScreen needs permission to find your Mac on the local network.", actionTitle: "Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
                } else {
                    NoticeRow(symbol: "exclamationmark.triangle.fill", text: problem, actionTitle: controller.status.phase == .paused || isFailed ? "Try Again" : nil) {
                        controller.resume()
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
                }
            }

            Spacer(minLength: 18)
            Divider()
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "cable.connector.horizontal")
                    .foregroundStyle(.secondary)
                Text("Connect a Thunderbolt cable for the lowest latency. SecondScreen switches automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    controller.openSettings?()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("Settings")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 500)
    }

    private var isFailed: Bool {
        if case .failed = controller.status.phase { return true }
        return false
    }

    @ViewBuilder
    private var statusLine: some View {
        switch controller.status.phase {
        case .searching:
            busy("Looking for Macs sharing their screen…")
        case .connecting(let name):
            busy("Connecting to \(name)…")
        case .pairing(let name):
            Text("Pairing with \(name)").foregroundStyle(.secondary)
        case .waitingForStream(let name):
            busy("Connected to \(name). Starting…")
        case .streaming(let name):
            Text("Showing \(name)'s screen").foregroundStyle(.secondary)
        case .paused:
            HStack(spacing: 8) {
                Text("Paused").foregroundStyle(.secondary)
                Button("Resume") { controller.resume() }
                    .controlSize(.small)
            }
        case .failed(let name):
            Text(name.isEmpty ? "Not connected" : "Not connected to \(name)").foregroundStyle(.secondary)
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .foregroundStyle(.secondary)
        }
    }

    private var hostsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Macs nearby")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 8)
            if controller.status.hosts.isEmpty {
                Text("On your main Mac, open SecondScreen and choose “Share this Mac's screen”. Both Macs need to be on the same Wi-Fi network or connected with a Thunderbolt cable.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .card()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(controller.status.hosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 { Divider().padding(.leading, 52) }
                        hostRow(host)
                    }
                }
                .card()
            }
        }
    }

    private func hostRow(_ host: DiscoveredHost) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(host.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    ForEach(host.links, id: \.self) { LinkBadge(link: $0) }
                }
            }
            Spacer()
            if isCurrent(host) {
                Text(controller.status.activeLink != nil ? "Connected" : "Connecting…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Button(host.isPaired ? "Connect" : "Pair") { controller.connect(host) }
                    .controlSize(.regular)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func isCurrent(_ host: DiscoveredHost) -> Bool {
        switch controller.status.phase {
        case .connecting(let name), .waitingForStream(let name), .streaming(let name), .pairing(let name):
            return name == host.name
        default:
            return false
        }
    }

    private func pairingCard(code: String) -> some View {
        let name = controller.pairingHostName ?? "your Mac"
        return VStack(spacing: 0) {
            Text("Check that \(name) shows the same code:")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            CodeText(code: code)
                .padding(.top, 12)
            if controller.pairingAwaitingPeer {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for you to confirm on \(name)…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 18)
            } else {
                HStack(spacing: 10) {
                    Button("Cancel") { controller.respondToPairing(false) }
                        .keyboardShortcut(.cancelAction)
                        .frame(maxWidth: .infinity)
                    Button("Codes Match") { controller.respondToPairing(true) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .padding(.top, 18)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .card()
    }
}

/// Menu bar popover for the receiver role.
struct DisplayPopoverView: View {
    let controller: DisplayController
    let openSettings: () -> Void
    let showHome: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AppGlyph(size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("SecondScreen").font(.headline)
                    Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
            }
            .padding(16)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let link = controller.status.activeLink {
                    HStack(spacing: 5) {
                        LinkBadge(link: link)
                        ForEach(controller.status.standbyLinks, id: \.self) { LinkBadge(link: $0, standby: true) }
                    }
                    HStack(spacing: 14) {
                        StatValue(value: String(format: "%.0f", controller.status.fps), unit: "fps")
                        StatValue(value: formatMs(controller.status.latencyMs), unit: "ms")
                        StatValue(value: String(format: "%.1f", controller.status.bitrateMbps), unit: "Mbps")
                    }
                }
                HStack {
                    if controller.status.phase == .paused {
                        Button("Resume") { controller.resume() }
                    } else {
                        Button("Disconnect") { controller.pause() }
                    }
                    Button("Show Window", action: showHome)
                }
            }
            .padding(16)
            Divider()
            HStack {
                Button("Settings…", action: openSettings)
                Spacer()
                Button("Quit SecondScreen") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .frame(width: 320)
    }

    private var summary: String {
        switch controller.status.phase {
        case .searching: "Looking for your Mac…"
        case .paused: "Paused"
        case .connecting(let name): "Connecting to \(name)…"
        case .pairing(let name): "Pairing with \(name)"
        case .waitingForStream(let name): "Connected to \(name)"
        case .streaming(let name): "Showing \(name)"
        case .failed: "Not connected"
        }
    }
}

/// Overlay shown on the full-screen stream when the mouse moves.
struct StreamHUDView: View {
    let model: StreamHUDModel
    let onDisconnect: () -> Void
    let onSettings: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 15, weight: .medium))
            Text(model.status.hostName ?? "SecondScreen")
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            if let link = model.status.activeLink {
                LinkBadge(link: link)
            }
            StatValue(value: String(format: "%.0f", model.status.fps), unit: "fps")
            StatValue(value: formatMs(model.status.latencyMs), unit: "ms")
            Divider().frame(height: 18)
            Button(action: onSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
            Button("Disconnect", action: onDisconnect)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
        .environment(\.colorScheme, .dark)
        .opacity(model.visible ? 1 : 0)
        .allowsHitTesting(model.visible)
        .fixedSize()
    }
}

/// Known pattern drawn on the virtual display during automated end-to-end tests.
struct TestPatternView: View {
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.white
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach([Color.red, .green, .blue, .yellow, .cyan, .pink, .black, .gray], id: \.self) { color in
                            color
                        }
                    }
                    .frame(height: geometry.size.height * 0.25)
                    LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                        .frame(height: geometry.size.height * 0.08)
                    // Full-width 1-pixel vertical stripes (0.5 pt on a Retina display): any horizontal resampling
                    // anywhere in the pipeline turns them grey or shifts their phase.
                    Canvas { context, size in
                        var x: CGFloat = 0
                        while x < size.width {
                            context.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)), with: .color(.black))
                            x += 1
                        }
                    }
                    .frame(height: 24)
                    HStack(alignment: .top, spacing: 24) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("SecondScreen test pattern").font(.system(size: 28, weight: .bold))
                            Text("The quick brown fox jumps over the lazy dog 0123456789").font(.system(size: 13))
                            Text("The quick brown fox jumps over the lazy dog 0123456789").font(.system(size: 11))
                            Text("The quick brown fox jumps over the lazy dog 0123456789").font(.system(size: 9))
                        }
                        .foregroundStyle(.black)
                        Spacer()
                        Canvas { context, size in
                            let cell: CGFloat = 1
                            for x in stride(from: 0, to: size.width, by: cell * 2) {
                                for y in stride(from: 0, to: size.height, by: cell * 2) {
                                    context.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(.black))
                                    context.fill(Path(CGRect(x: x + cell, y: y + cell, width: cell, height: cell)), with: .color(.black))
                                }
                            }
                        }
                        .frame(width: 160, height: 120)
                        // 1-pixel horizontal lines: shows vertical resampling the same way the stripe band shows horizontal.
                        Canvas { context, size in
                            var y: CGFloat = 0
                            while y < size.height {
                                context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(.black))
                                y += 1
                            }
                        }
                        .frame(width: 120, height: 120)
                    }
                    .padding(24)
                    TimelineView(.animation) { timeline in
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
                        Canvas { context, size in
                            let x = size.width * phase
                            context.fill(Path(CGRect(x: x, y: 0, width: 40, height: size.height)), with: .color(.orange))
                        }
                    }
                    .frame(height: 60)
                    Spacer()
                }
            }
        }
        .ignoresSafeArea()
    }
}
