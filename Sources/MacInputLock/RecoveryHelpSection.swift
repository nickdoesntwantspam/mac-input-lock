import AppKit
import SwiftUI
import SystemConfiguration

/// Collapsed "If you can't unlock" section in the control window (`ux/s2-flows.md` §7, D8).
/// Never shows the unlock sequence.
struct RecoveryHelpSection: View {
    @State private var isExpanded = false
    @State private var copiedLine: String?

    private let sshCommand = RecoveryCommands.ssh(
        userName: NSUserName(),
        localHostName: SCDynamicStoreCopyLocalHostName(nil) as String?
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("If you can't unlock")
                        .font(.callout.weight(.semibold))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            Text(verbatim: "Press \(InstantLockShortcut.symbol). If that doesn't work, you can end Mac Input Lock from another device without losing work.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: KeepAwakePolicy.helpText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isExpanded {
                expandedContent
                    .padding(.top, 6)
            }
        }
        .padding(16)
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "Set this up before you need it")
                .font(.caption.weight(.semibold))
            Text(verbatim: "This backup uses Remote Login, a built-in macOS feature that lets you sign in to this Mac from another computer on your network with your Mac user name and password. It only works if it was turned on before input was locked.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Sharing Settings…") {
                Self.openSharingSettings()
            }
            .font(.caption)

            Text(verbatim: "If you're ever stuck")
                .font(.caption.weight(.semibold))
                .padding(.top, 4)
            Text(verbatim: "On another Mac or PC (or a phone with an SSH app), run:")
                .font(.caption)
            commandRow(sshCommand)
            commandRow(RecoveryCommands.pkill)
            Text(verbatim: "Input comes back right away, and your other apps stay open.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: "Last resort: hold the power button until the Mac turns off. Unsaved work may be lost.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)

            Text(verbatim: "Only people who know this Mac's password can use Remote Login. You can turn it off in the same settings at any time.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func commandRow(_ line: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: line)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button(copiedLine == line ? "Copied" : "Copy") {
                copy(line)
            }
            .font(.caption)
        }
        .padding(.leading, 12)
    }

    private func copy(_ line: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(line, forType: .string)
        copiedLine = line
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedLine == line {
                copiedLine = nil
            }
        }
    }

    /// Opens System Settings → General → Sharing; falls back to System Settings itself.
    private static func openSharingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension"),
           NSWorkspace.shared.open(url) {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
