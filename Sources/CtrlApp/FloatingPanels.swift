import AppKit
import CtrlCore
import SwiftUI

// MARK: - Non-Activating Ambient Panel Base

/// Floating non-activating panel so ambient pills, answer cards, and confirmation bars
/// NEVER steal keyboard focus away from the active app (Mail, Slack, Ghostty, Safari).
final class NonActivatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Key-capable floating panel for the Spotlight-style Command Bar (auto-dismisses on resignKey or Esc).
final class KeyCapablePanel: NSPanel {
    var onDismiss: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }
}

// MARK: - Ambient HUD Panel Coordinator (Pill, Answer Card, Confirmation Bar)

@MainActor
final class AmbientHUDManager {
    private let controller: AppController
    private var panel: NonActivatingPanel?
    private var clickOutsideMonitor: Any?

    init(controller: AppController) {
        self.controller = controller
    }

    func update(for state: HUDState) {
        switch state {
        case .idle:
            if controller.isLiveListening {
                show(view: AnyView(LiveArmedPillView(controller: controller)), width: 158, height: 30, dismissOnClickAway: false)
            } else {
                hide()
            }
        case .listening, .acting, .error:
            show(view: AnyView(EdgePillView(controller: controller)), width: 410, height: 42, dismissOnClickAway: false)
        case .answer:
            show(view: AnyView(AnswerCardView(controller: controller)), width: 480, height: 240, dismissOnClickAway: true)
        case .confirming:
            show(view: AnyView(ConfirmationBarView(controller: controller)), width: 520, height: 84, dismissOnClickAway: false)
        }
    }

    func hide() {
        removeClickMonitor()
        panel?.orderOut(nil)
    }

    private func show(view: AnyView, width: CGFloat, height: CGFloat, dismissOnClickAway: Bool) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = visible.midX - width / 2
        let y = visible.maxY - height - 12
        let frame = NSRect(x: x, y: y, width: width, height: height)

        let p: NonActivatingPanel
        if let existing = panel {
            p = existing
        } else {
            p = NonActivatingPanel(contentRect: frame)
            panel = p
        }

        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        p.contentView = hosting
        p.setFrame(frame, display: true)
        p.orderFrontRegardless()

        if dismissOnClickAway {
            installClickMonitor(for: p)
        } else {
            removeClickMonitor()
        }
    }

    private func installClickMonitor(for panel: NSPanel) {
        removeClickMonitor()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.panel, p.isVisible else { return }
                let loc = NSEvent.mouseLocation
                if !p.frame.contains(loc) {
                    self.controller.dismissHUD()
                }
            }
        }
    }

    private func removeClickMonitor() {
        if let mon = clickOutsideMonitor {
            NSEvent.removeMonitor(mon)
            clickOutsideMonitor = nil
        }
    }
}

// MARK: - Ambient SwiftUI Views (Zero Vibeslop)

struct LiveArmedPillView: View {
    let controller: AppController

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.green)
                .frame(width: 7, height: 7)
            Text("Live")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 2)
            Button("Stop") {
                controller.stopLiveListening()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Stop Live Listening (or press Esc twice)")
            Button {
                controller.onOpenSettings?()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open ctrl Settings")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.green.opacity(0.35), lineWidth: 0.75))
    }
}

struct EdgePillView: View {
    let controller: AppController

    var body: some View {
        HStack(spacing: 10) {
            switch controller.hudState {
            case .listening(let transcript, let level, let liveMode):
                Circle()
                    .fill(liveMode ? Color.green : Color.accentColor)
                    .frame(width: 8, height: 8)
                    .scaleEffect(1.0 + CGFloat(level) * 0.45)
                Text(transcript.isEmpty ? "Listening…" : transcript)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(.primary)
                if liveMode {
                    Spacer(minLength: 4)
                    Button("Stop") {
                        controller.stopLiveListening()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            case .acting(let status):
                ProgressView()
                    .controlSize(.small)
                Text(status)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
            case .error(let msg):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 12))
                Text(msg)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
    }
}

struct AnswerCardView: View {
    let controller: AppController

    var body: some View {
        if case .answer(let text, let isStreaming) = controller.hudState {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("⌃ ctrl")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if isStreaming {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help("Copy answer")
                    Button {
                        controller.dismissHUD()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss (Esc)")
                }

                ScrollView {
                    Text(Self.markdownAttributed(text))
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        }
    }

    private static func markdownAttributed(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

struct ConfirmationBarView: View {
    let controller: AppController

    var body: some View {
        if case .confirming(let summary, let risk, _) = controller.hudState {
            HStack(spacing: 12) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Confirm \(risk.rawValue.replacingOccurrences(of: "_", with: " "))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(summary)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                }

                Spacer(minLength: 8)

                Button("Cancel") {
                    controller.resolveConfirmation(approved: false)
                }
                .keyboardShortcut(.cancelAction)

                Button("Allow") {
                    controller.resolveConfirmation(approved: true)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.orange.opacity(0.45), lineWidth: 1))
        }
    }
}

// MARK: - Spotlight-Style Command Bar

@MainActor
final class CommandBarManager {
    private let controller: AppController
    private var panel: KeyCapablePanel?

    init(controller: AppController) {
        self.controller = controller
    }

    func toggle() {
        if let p = panel, p.isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let width: CGFloat = 560
        let height: CGFloat = 58
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: visible.midX - width / 2, y: visible.midY + 140, width: width, height: height)

        let p: KeyCapablePanel
        if let existing = panel {
            p = existing
        } else {
            p = KeyCapablePanel(contentRect: frame)
            p.onDismiss = { [weak self] in self?.hide() }
            panel = p
        }

        let root = CommandBarView(
            isLiveListening: controller.isLiveListening,
            onSubmit: { [weak self] text in
                self?.hide()
                self?.controller.submitUserRequest(text)
            },
            onCancel: { [weak self] in
                self?.hide()
            },
            onStopLive: { [weak self] in
                self?.controller.stopLiveListening()
                self?.hide()
            },
            onOpenSettings: { [weak self] in
                self?.hide()
                self?.controller.onOpenSettings?()
            }
        )
        p.contentView = NSHostingView(rootView: root)
        p.setFrame(frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

struct CommandBarView: View {
    @State private var query = ""
    @FocusState private var focused: Bool
    let isLiveListening: Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    let onStopLive: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text("⌃")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("Ask ctrl or give a command…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($focused)
                .onSubmit {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    query = ""
                    onSubmit(trimmed)
                }
            if !query.isEmpty {
                Button("Run") {
                    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    query = ""
                    onSubmit(trimmed)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                if isLiveListening {
                    Button("Stop Live") {
                        onStopLive()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button {
                    onOpenSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open ctrl Settings")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.16), lineWidth: 0.75))
        .onAppear { focused = true }
        .onExitCommand { onCancel() }
    }
}
