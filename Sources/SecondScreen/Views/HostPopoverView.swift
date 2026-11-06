import SecondScreenKit
import SwiftUI

struct HostPopoverView: View {
    let controller: HostController
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if !controller.hasScreenRecordingPermission {
                    NoticeRow(symbol: "exclamationmark.triangle.fill", text: "Screen Recording permission is needed to show your screen on the other device.", actionTitle: "Fix…") {
                        controller.showPermissionWindow()
                    }
                }
                if let problem = controller.listenerProblem {
                    if problem.contains("Local Network") {
                        NoticeRow(symbol: "wifi.exclamationmark", text: "SecondScreen needs permission to be found on the local network.", actionTitle: "Open Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                        }
                    } else {
                        NoticeRow(symbol: "wifi.exclamationmark", text: problem)
                    }
                }
                if let problem = controller.soundProblem {
                    switch problem {
                    case .permissionDenied:
                        NoticeRow(symbol: "speaker.slash.fill", text: "To play sound on a second screen, allow SecondScreen in Privacy & Security > Screen & System Audio Recording, under System Audio Recording Only.", actionTitle: "Open Settings") {
                            controller.dismissSoundProblem()
                            controller.openSoundPermissionSettings()
                        }
                    case .failed(let message):
                        NoticeRow(symbol: "speaker.slash.fill", text: message)
                    }
                }
                if !controller.settings.sharingEnabled {
                    emptyState(symbol: "pause.circle", title: "Sharing is off", detail: "Turn sharing on to use another Mac or a tablet as a second screen.")
                } else if controller.receivers.isEmpty {
                    emptyState(symbol: "display.2", title: "No second screen connected", detail: "Open SecondScreen on your other Mac, or connect your Android tablet with a USB-C cable.")
                } else {
                    ForEach(controller.receivers) { receiver in
                        ReceiverCard(status: receiver, sound: controller.canMoveSound ? ReceiverCard.Sound(
                            isOn: controller.playsSound(receiver),
                            set: { controller.setSound($0, for: receiver) }
                        ) : nil)
                    }
                }
            }
            .padding(16)

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Quality")
                    .font(.subheadline.weight(.medium))
                Picker("Quality", selection: Binding(get: { controller.settings.quality }, set: { controller.setQuality($0) })) {
                    ForEach(QualityPreset.allCases) { preset in
                        Text(preset.title).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(controller.settings.quality.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(16)

            Divider()
            PopoverFooter(openSettings: openSettings)
        }
        .frame(width: 340)
    }

    private var header: some View {
        HStack(spacing: 10) {
            AppGlyph(size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("SecondScreen")
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("Sharing", isOn: Binding(get: { controller.settings.sharingEnabled }, set: { controller.setSharing($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .help(controller.settings.sharingEnabled ? "Turn sharing off" : "Turn sharing on")
        }
    }

    private var subtitle: String {
        guard controller.settings.sharingEnabled else { return "Sharing is off" }
        let streaming = controller.receivers.filter { $0.phase == .streaming }.count
        switch streaming {
        case 0: return "Ready for a second screen"
        case 1: return "Sharing with 1 screen"
        default: return "Sharing with \(streaming) screens"
        }
    }

    private func emptyState(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }
}

struct ReceiverCard: View {
    struct Sound {
        var isOn: Bool
        var set: @MainActor (Bool) -> Void
    }

    let status: ReceiverStatus
    /// Nil when this Mac cannot move its sound (macOS older than 14.2).
    var sound: Sound?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: status.deviceSymbol)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(status.phase == .streaming ? Color.accentColor : .secondary)
                .frame(width: 30, height: 26)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(status.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(status.phaseText)
                        .font(.caption)
                        .foregroundStyle(status.phase == .failed ? Color.orange : .secondary)
                }

                if status.link != nil || !status.standbyLinks.isEmpty {
                    HStack(spacing: 5) {
                        if let link = status.link { LinkBadge(link: link) }
                        ForEach(status.standbyLinks, id: \.self) { LinkBadge(link: $0, standby: true) }
                    }
                }

                if status.phase == .streaming {
                    HStack(spacing: 14) {
                        if status.isIdle {
                            StatValue(value: "idle", unit: "")
                                .help("Nothing changed on this screen in the last second")
                        } else {
                            StatValue(value: String(format: "%.0f", status.fps), unit: "fps")
                        }
                        StatValue(value: formatMs(status.latencyMs), unit: "ms")
                        StatValue(value: String(format: "%.1f", status.bitrateMbps), unit: "Mbps")
                    }
                    if let width = status.streamWidth, let height = status.streamHeight {
                        Text(verbatim: "\(width) × \(height) · \(status.codec == .hevc ? "HEVC" : "H.264")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                if status.isAndroid, let battery = status.batteryPercent {
                    HStack(spacing: 5) {
                        Image(systemName: status.batterySymbol)
                            .foregroundStyle(status.charging == true ? Color.green : .secondary)
                        Text(batteryText(battery))
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if let message = status.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if status.phase == .streaming, let sound {
                    soundRow(sound)
                }
            }
        }
        .padding(12)
        .card()
    }

    @ViewBuilder
    private func soundRow(_ sound: Sound) -> some View {
        Divider()
            .padding(.vertical, 2)
        if status.supportsAudio {
            HStack(spacing: 7) {
                Image(systemName: sound.isOn ? "speaker.wave.2.fill" : "speaker.wave.2")
                    .foregroundStyle(sound.isOn ? Color.accentColor : .secondary)
                    .frame(width: 18, alignment: .leading)
                Text("Play this Mac's sound here")
                    .font(.callout)
                Spacer(minLength: 6)
                Toggle("Play this Mac's sound here", isOn: Binding(get: { sound.isOn }, set: { sound.set($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
            .help(sound.isOn ? "Sound plays on \(status.name); this Mac stays silent" : "Sound plays on this Mac")
        } else {
            Label("Update SecondScreen on this \(status.isAndroid ? "tablet" : "Mac") to play sound on it", systemImage: "speaker.slash")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func batteryText(_ percent: Int) -> String {
        guard status.charging == true else { return "\(percent)% · Not charging" }
        if let watts = status.chargingWatts, watts >= 0.5 {
            return String(format: "%d%% · Charging at %.1f W", percent, watts)
        }
        return "\(percent)% · Charging"
    }
}
