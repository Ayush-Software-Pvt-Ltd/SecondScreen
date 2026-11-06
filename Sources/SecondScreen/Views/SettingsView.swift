import SecondScreenKit
import SwiftUI

struct SettingsView: View {
    let settings: AppSettings
    let trust: TrustStore
    let role: AppRole
    let onForget: (String) -> Void
    let onChangeRole: () -> Void
    let onLocalConnectionsChanged: (Bool) -> Void
    let onQualityChanged: (QualityPreset) -> Void
    let onRevealLogs: () -> Void

    @State private var peers: [PairedPeer] = []
    @State private var approvals: [DeviceApproval] = []
    @State private var confirmRoleChange = false

    var body: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Role") {
                    HStack {
                        Text(role == .host ? "Shares its screen" : "Is a second screen")
                        Button("Change…") { confirmRoleChange = true }
                    }
                }
                if settings.canManageLoginItem {
                    Toggle("Open at login", isOn: Binding(get: { settings.launchAtLogin }, set: { settings.setLaunchAtLogin($0) }))
                }
            }

            if role == .host {
                Section("Quality") {
                    Picker("Quality", selection: Binding(get: { settings.quality }, set: { onQualityChanged($0) })) {
                        ForEach(QualityPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(settings.quality.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("Display") {
                    Toggle(isOn: Binding(get: { settings.pixelPerfect }, set: { settings.pixelPerfect = $0 })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pixel-perfect mode")
                            Text("While showing the other Mac, use this screen's native resolution so every pixel is shown exactly. Your resolution comes back when you disconnect.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section(role == .host ? "Paired devices" : "Paired Mac") {
                let relevant = peers.filter { $0.role == (role == .host ? .display : .host) }
                if relevant.isEmpty {
                    Text("None yet").foregroundStyle(.secondary)
                }
                ForEach(relevant) { peer in
                    deviceRow(symbol: peer.isAndroid ? "ipad.landscape" : "laptopcomputer", name: peer.name, detail: "Paired \(peer.pairedAt.formatted(date: .abbreviated, time: .omitted)) · connects over Wi-Fi") {
                        onForget(peer.id)
                        reload()
                    }
                }
            }

            if role == .host {
                Section("Allowed on USB") {
                    if approvals.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(approvals) { approval in
                        deviceRow(symbol: approval.deviceId.hasPrefix("usb:") ? "ipad.landscape" : "hammer", name: approval.name, detail: approval.allowed ? "Allowed" : "Not allowed") {
                            onForget(approval.deviceId)
                            reload()
                        }
                    }
                }
                Section("Developer") {
                    Toggle(isOn: Binding(get: { settings.allowLocalConnections }, set: {
                        settings.allowLocalConnections = $0
                        onLocalConnectionsChanged($0)
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow emulator and adb connections")
                            Text("Accepts the Android app over `adb reverse tcp:\(String(WireProtocol.localTCPPort)) tcp:\(String(WireProtocol.localTCPPort))` or from the emulator. Each device still needs your approval.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Diagnostics") {
                LabeledContent("Device ID", value: Fingerprint.short((try? LocalIdentity.loadOrCreate().fingerprint) ?? ""))
                LabeledContent("Version", value: DeviceInfo.appVersion)
                Button("Show Log File", action: onRevealLogs)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: role == .host ? 700 : 540)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .trustStoreDidChange)) { _ in reload() }
        .confirmationDialog("Change this Mac's role?", isPresented: $confirmRoleChange) {
            Button("Change Role", role: .destructive, action: onChangeRole)
        } message: {
            Text("SecondScreen restarts and asks what this Mac should do. Paired devices are kept.")
        }
    }

    private func deviceRow(symbol: String, name: String, detail: String, onForget: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Forget", role: .destructive, action: onForget)
                .controlSize(.small)
        }
    }

    private func reload() {
        peers = trust.pairedPeers.sorted { $0.pairedAt > $1.pairedAt }
        approvals = trust.approvals.sorted { $0.decidedAt > $1.decidedAt }
    }
}
