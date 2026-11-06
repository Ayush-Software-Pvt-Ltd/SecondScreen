import SecondScreenKit
import SwiftUI

/// The app's mark: two overlapping screens on a blue gradient tile, matching the app icon.
struct AppGlyph: View {
    var size: CGFloat = 56

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color(red: 0.27, green: 0.56, blue: 1.0), Color(red: 0.36, green: 0.30, blue: 0.93)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.18), radius: size * 0.06, y: size * 0.03)
        .accessibilityHidden(true)
    }
}

/// Bottom row of the menu bar popovers: real buttons, so quitting is easy to find.
struct PopoverFooter: View {
    let openSettings: () -> Void

    var body: some View {
        HStack {
            Button(action: openSettings) {
                Label("Settings…", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)
            .help("Settings (⌘,)")
            Spacer()
            Button {
                NSApp.terminate(nil)
            } label: {
                Label("Quit SecondScreen", systemImage: "power")
            }
            .keyboardShortcut("q", modifiers: .command)
            .help("Quit SecondScreen (⌘Q)")
        }
        .buttonStyle(.bordered)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Capsule showing which physical link a connection uses.
struct LinkBadge: View {
    let link: LinkKind
    var standby = false

    var body: some View {
        Label(standby ? "\(link.displayName) standby" : link.displayName, systemImage: link.symbolName)
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .foregroundStyle(standby ? Color.secondary : tint)
            .background(Capsule().fill((standby ? Color.secondary : tint).opacity(0.13)))
            .lineLimit(1)
            .fixedSize()
    }

    private var tint: Color {
        link.isCable || link == .loopback ? .green : .blue
    }
}

/// A number with a small unit, e.g. "60 fps".
struct StatValue: View {
    let value: String
    let unit: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(value)
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

/// Rounded panel background used for list rows and cards.
struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06))
            )
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

/// Inline warning row with an optional action.
struct NoticeRow: View {
    let symbol: String
    let text: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.orange)
                .font(.body)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.orange.opacity(0.1)))
    }
}

extension ReceiverStatus {
    var deviceSymbol: String { isAndroid ? "ipad.landscape" : "laptopcomputer" }

    var phaseText: String {
        switch phase {
        case .connecting: "Connecting…"
        case .pairing: "Pairing…"
        case .awaitingApproval: "Waiting for approval"
        case .starting: "Starting…"
        case .streaming: "Connected"
        case .reconnecting: "Reconnecting…"
        case .failed: "Problem"
        }
    }

    var batterySymbol: String {
        guard let percent = batteryPercent else { return "battery.0percent" }
        let level: String
        switch percent {
        case ..<13: level = "0"
        case ..<38: level = "25"
        case ..<63: level = "50"
        case ..<88: level = "75"
        default: level = "100"
        }
        return charging == true ? "battery.100percent.bolt" : "battery.\(level)percent"
    }
}

func formatMs(_ value: Double?) -> String {
    guard let value else { return "–" }
    return value < 10 ? String(format: "%.1f", value) : String(format: "%.0f", value)
}
