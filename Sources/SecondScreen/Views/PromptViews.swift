import SecondScreenKit
import SwiftUI

struct PairingPromptView: View {
    let prompt: PairingPrompt
    let onRespond: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 30)
            Text("Pair with “\(prompt.peerName)”?")
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.top, 14)
            Text("Make sure \(prompt.peerName) shows the same code:")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            CodeText(code: prompt.code)
                .padding(.top, 16)
            Text("After pairing, it connects automatically whenever both Macs are nearby.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)
            HStack(spacing: 10) {
                Button("Cancel") { onRespond(false) }
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button("Pair") { onRespond(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 28)
        .frame(width: 380)
    }
}

/// A six digit pairing code, "482 913".
struct CodeText: View {
    let code: String

    var body: some View {
        Text(PairingCrypto.formatted(code))
            .font(.system(size: 40, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .tracking(3)
            .textSelection(.disabled)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
    }
}

struct ApprovalPromptView: View {
    let prompt: ApprovalPrompt
    let onRespond: (Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: prompt.kind == .usb ? "ipad.landscape" : "hammer")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 30)
            Text(title)
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
                .padding(.top, 14)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            HStack(spacing: 10) {
                Button("Don't Allow") { onRespond(false) }
                    .keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity)
                Button(prompt.kind == .usb ? "Use as Second Screen" : "Allow") { onRespond(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 28)
        .frame(width: 400)
    }

    private var title: String {
        switch prompt.kind {
        case .usb: "Use “\(prompt.deviceName)” as a second screen?"
        case .local: "Allow “\(prompt.deviceName)” to connect?"
        }
    }

    private var detail: String {
        switch prompt.kind {
        case .usb:
            "SecondScreen opens on the tablet and shows an extra desktop of this Mac. The tablet keeps charging over the cable. While it is a second screen, its file transfer mode is unavailable."
        case .local:
            "A device on the developer connection (the Android emulator or adb) wants to show this Mac's screen. Only allow devices you are testing with."
        }
    }
}

struct PermissionView: View {
    let onOpenSettings: () -> Void
    let onRelaunch: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            AppGlyph(size: 56)
                .padding(.top, 30)
            Text("Allow Screen Recording")
                .font(.title3.weight(.bold))
                .padding(.top, 14)
            Text("SecondScreen sends the picture of its virtual display to your other device. macOS requires Screen Recording permission for that. Nothing is recorded or saved.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 8) {
                step(1, "Click Open System Settings.")
                step(2, "Turn on SecondScreen under Screen & System Audio Recording.")
                step(3, "If macOS asks, choose Quit & Reopen.")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .padding(.top, 18)

            HStack(spacing: 10) {
                Button("Reopen SecondScreen", action: onRelaunch)
                    .frame(maxWidth: .infinity)
                Button("Open System Settings", action: onOpenSettings)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding(.top, 20)
            .padding(.bottom, 24)
        }
        .padding(.horizontal, 28)
        .frame(width: 430)
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor))
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
