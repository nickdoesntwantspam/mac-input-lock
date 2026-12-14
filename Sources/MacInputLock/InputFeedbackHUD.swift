import AppKit
import SwiftUI

@MainActor
final class InputFeedbackHUDController {
    static let shared = InputFeedbackHUDController()

    private var panel: NSPanel?
    private var dismissalTask: Task<Void, Never>?
    private var reminderPanel: NSPanel?
    private var reminderDismissalTask: Task<Void, Never>?

    func show(_ feedback: InputFeedback, titleOverride: String? = nil) {
        dismissReminder()
        dismissalTask?.cancel()
        panel?.close()

        let size = NSSize(width: 240, height: 200)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(
            rootView: InputFeedbackHUDView(
                feedback: feedback,
                title: titleOverride ?? feedback.title
            )
        )

        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - size.width / 2,
                y: frame.midY - size.height / 2
            ))
        } else {
            panel.center()
        }

        panel.alphaValue = 1
        panel.orderFrontRegardless()
        self.panel = panel

        dismissalTask = Task { [weak self, weak panel] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, let panel else { return }

            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0.45
            NSAnimationContext.current.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0
            NSAnimationContext.endGrouping()

            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            panel.close()
            if self?.panel === panel {
                self?.panel = nil
            }
        }
    }

    func showReminder(for mode: InputBlockMode) {
        dismissReminder()

        let hosting = NSHostingView(rootView: LockReminderPillView(mode: mode))
        let fitting = hosting.fittingSize
        let size = NSSize(width: max(fitting.width, 320), height: max(fitting.height, 44))

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = hosting

        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - size.width / 2,
                y: frame.minY + 72
            ))
        } else {
            panel.center()
        }

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        reminderPanel = panel

        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0.2
        panel.animator().alphaValue = 1
        NSAnimationContext.endGrouping()

        reminderDismissalTask = Task { [weak self, weak panel] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled, let panel else { return }

            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0.35
            NSAnimationContext.current.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0
            NSAnimationContext.endGrouping()

            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            panel.close()
            if self?.reminderPanel === panel {
                self?.reminderPanel = nil
            }
        }
    }

    func dismissReminder() {
        reminderDismissalTask?.cancel()
        reminderDismissalTask = nil
        reminderPanel?.close()
        reminderPanel = nil
    }
}

private struct InputFeedbackHUDView: View {
    let feedback: InputFeedback
    let title: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var didTransition = false

    private var tint: Color {
        switch feedback.tint {
        case .red: .red
        case .green: .green
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.16))
                    .frame(width: 104, height: 104)

                Image(systemName: feedback.initialSymbol)
                    .opacity(didTransition ? 0 : 1)
                    .scaleEffect(didTransition ? 0.72 : 1)

                Image(systemName: feedback.finalSymbol)
                    .opacity(didTransition ? 1 : 0)
                    .scaleEffect(didTransition ? 1 : 0.72)
                    .rotationEffect(.degrees(didTransition ? 0 : -10))
            }
            .font(.system(size: 54, weight: .semibold))
            .foregroundStyle(tint)

            Text(title)
                .font(.headline)
                .opacity(didTransition ? 1 : 0)
                .offset(y: didTransition ? 0 : 5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.16))
        }
        .padding(2)
        .task {
            if reduceMotion {
                didTransition = true
                return
            }
            try? await Task.sleep(for: .milliseconds(180))
            withAnimation(.spring(response: 0.48, dampingFraction: 0.68)) {
                didTransition = true
            }
        }
    }
}

private struct LockReminderPillView: View {
    let mode: InputBlockMode

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.red)
            Text("\(mode.lockedTitle) · Type your unlock sequence or press \(InstantLockShortcut.symbol)")
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(.primary.opacity(0.14), lineWidth: 1)
        }
        .padding(2)
    }
}
