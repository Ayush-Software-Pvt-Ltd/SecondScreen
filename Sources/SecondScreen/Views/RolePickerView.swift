import SwiftUI

struct RolePickerView: View {
    let onChoose: (AppRole) -> Void
    @State private var selection: AppRole?

    var body: some View {
        VStack(spacing: 0) {
            AppGlyph(size: 64)
                .padding(.top, 36)
            Text("Welcome to SecondScreen")
                .font(.title.weight(.bold))
                .padding(.top, 16)
            Text("Choose what this Mac should do. You can change this later in Settings.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 6)

            HStack(spacing: 14) {
                RoleCard(
                    symbol: "laptopcomputer",
                    title: "Share this Mac's screen",
                    detail: "This is your main Mac. Its desktop extends onto another Mac or an Android tablet.",
                    selected: selection == .host
                ) { selection = .host }
                RoleCard(
                    symbol: "display",
                    title: "Be a second screen",
                    detail: "This Mac shows an extra desktop of your main Mac, over Wi-Fi or a Thunderbolt cable.",
                    selected: selection == .display
                ) { selection = .display }
            }
            .padding(.top, 26)

            Button {
                if let selection { onChoose(selection) }
            } label: {
                Text("Continue")
                    .frame(minWidth: 120)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(selection == nil)
            .padding(.top, 26)
            .padding(.bottom, 30)
        }
        .padding(.horizontal, 32)
        .frame(width: 600)
    }
}

private struct RoleCard: View {
    let symbol: String
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .regular))
                        .foregroundStyle(selected ? Color.accentColor : .primary)
                        .frame(height: 34)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.5))
                }
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 168, alignment: .topLeading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
