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
    private enum LayoutKind: Equatable {
        case hidden
        case liveArmed
        case edgePill
        case answer
    }

    private let controller: AppController
    private var panel: NonActivatingPanel?
    private var hostingView: NSHostingView<AmbientHUDRootView>?
    private var currentLayout: LayoutKind = .hidden
    private var lastAppliedSize: CGSize = .zero
    private var clickOutsideMonitor: Any?

    init(controller: AppController) {
        self.controller = controller
    }

    /// H6: Reuses ONE persistent `NSHostingView<AmbientHUDRootView>` so audio-level ticks (25 Hz)
    /// and streaming answer tokens never recreate the view hierarchy or reset ScrollView selection.
    func update(for state: HUDState) {
        let nextLayout: LayoutKind
        let size: CGSize
        let dismissOnClickAway: Bool

        switch state {
        case .idle:
            if controller.isLiveListening {
                nextLayout = .liveArmed
                size = CGSize(width: 224, height: 30)
                dismissOnClickAway = false
            } else {
                hide()
                return
            }
        case .listening, .thinking, .acting, .error:
            nextLayout = .edgePill
            size = CGSize(width: 340, height: 34)
            dismissOnClickAway = false
        case .answer(let text, _):
            nextLayout = .answer
            size = Self.measureAnswerSize(for: text)
            dismissOnClickAway = true
        }

        // Fast path: same layout & size already visible — @Observable SwiftUI updates in place with zero AppKit churn!
        if currentLayout == nextLayout, let p = panel, p.isVisible {
            let dw = abs(size.width - lastAppliedSize.width)
            let dh = abs(size.height - lastAppliedSize.height)
            if dw < 6 && dh < 6 {
                return
            }
            resizeKeepingTopEdge(panel: p, to: size)
            lastAppliedSize = size
            return
        }
        currentLayout = nextLayout
        lastAppliedSize = size
        show(width: size.width, height: size.height, dismissOnClickAway: dismissOnClickAway)
    }

    /// Content-hugging height for the compact Winamp-shade answer pill (zero dead space below short replies).
    private static func measureAnswerSize(for text: String) -> CGSize {
        let width: CGFloat = 430
        let contentWidth = width - 24 // 12pt horizontal padding on each side
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5),
            .paragraphStyle: para,
        ]
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: contentWidth, height: 1200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        // Header strip (~26pt) + top/bottom padding & divider (~24pt) + measured text height
        let desired = ceil(rect.height) + 54
        let clamped = min(max(desired, 72), 320)
        return CGSize(width: width, height: clamped)
    }

    private func resizeKeepingTopEdge(panel: NonActivatingPanel, to size: CGSize) {
        let cur = panel.frame
        let newOrigin = NSPoint(x: cur.midX - size.width / 2, y: cur.maxY - size.height)
        let nextFrame = NSRect(origin: newOrigin, size: size)
        hostingView?.frame = NSRect(origin: .zero, size: size)
        panel.setFrame(nextFrame, display: true)
    }

    func hide() {
        currentLayout = .hidden
        lastAppliedSize = .zero
        removeClickMonitor()
        panel?.orderOut(nil)
    }

    private func show(width: CGFloat, height: CGFloat, dismissOnClickAway: Bool) {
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
            let hosting = NSHostingView(rootView: AmbientHUDRootView(controller: controller))
            hosting.autoresizingMask = [.width, .height]
            p.contentView = hosting
            self.hostingView = hosting
            self.panel = p
        }

        hostingView?.frame = NSRect(origin: .zero, size: frame.size)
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

private struct AmbientHUDRootView: View {
    let controller: AppController

    var body: some View {
        Group {
            switch controller.hudState {
            case .idle:
                if controller.isLiveListening {
                    LiveArmedPillView(controller: controller)
                } else {
                    EmptyView()
                }
            case .listening, .thinking, .acting, .error:
                EdgePillView(controller: controller)
            case .answer:
                AnswerCardView(controller: controller)
            }
        }
    }
}

struct LiveArmedPillView: View {
    let controller: AppController

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(controller.isLivePaused ? Color.orange : Color.green)
                .frame(width: 7, height: 7)
            Text(controller.isLivePaused ? "Paused" : "Live")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 2)
            if controller.isLivePaused {
                Button("Resume") {
                    controller.resumeLiveListening()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .help("Resume Live Listening (or say \"resume control\")")
            } else {
                Button("Pause") {
                    controller.pauseLiveListening()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Pause Live Listening (or say \"pause control\")")
            }
            Button("Stop") {
                controller.stopLiveListening(disablePersisted: true)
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
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder((controller.isLivePaused ? Color.orange : Color.green).opacity(0.35), lineWidth: 0.75))
    }
}

struct EdgePillView: View {
    let controller: AppController

    private var isThinking: Bool {
        if case .thinking = controller.hudState { return true }
        return false
    }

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
                        controller.stopLiveListening(disablePersisted: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            case .thinking(let status):
                Image(systemName: "brain")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.purple)
                ProgressView()
                    .controlSize(.small)
                Text(status)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary)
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
        .overlay(
            Capsule().strokeBorder(
                isThinking ? Color.purple.opacity(0.45) : Color.primary.opacity(0.12),
                lineWidth: isThinking ? 1.0 : 0.5
            )
        )
    }
}

struct AnswerCardView: View {
    let controller: AppController
    @State private var justCopied = false

    private var dotColor: Color {
        if controller.isLiveListening {
            return controller.isLivePaused ? .orange : .green
        }
        return .accentColor
    }

    var body: some View {
        if case .answer(let text, let isStreaming) = controller.hudState {
            VStack(alignment: .leading, spacing: 6) {
                // Compact Winamp-shade header matching LiveArmedPillView's exact scale & controls
                HStack(spacing: 7) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Text("ctrl")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    if isStreaming {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 4)
                    Button(justCopied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        justCopied = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            justCopied = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Copy answer")
                    Button("×") {
                        controller.dismissHUD()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("Dismiss (Esc)")
                }

                Divider()
                    .opacity(0.35)

                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                                Spacer().frame(height: 3)
                            } else {
                                Text(Self.markdownAttributed(line))
                                    .font(.system(size: 12.5))
                                    .lineSpacing(2.5)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(dotColor.opacity(0.30), lineWidth: 0.75)
            )
        }
    }

    private static func markdownAttributed(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

// MARK: - Spotlight-Style Command Bar

@MainActor
final class CommandBarManager {
    private let controller: AppController
    private var panel: KeyCapablePanel?
    /// H2: Remember the app focused before Command Bar opened so submitting restores focus first.
    private var previousApp: NSRunningApplication?

    init(controller: AppController) {
        self.controller = controller
    }

    func toggle() {
        if let p = panel, p.isVisible {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    func show() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }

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
            p.onDismiss = { [weak self] in self?.hide(restoreFocus: false) }
            panel = p
        }

        let root = CommandBarView(
            isLiveListening: controller.isLiveListening,
            onSubmit: { [weak self] text in
                self?.submitRestoringPreviousApp(text)
            },
            onCancel: { [weak self] in
                self?.hide(restoreFocus: true)
            },
            onStopLive: { [weak self] in
                self?.controller.stopLiveListening(disablePersisted: true)
                self?.hide(restoreFocus: true)
            },
            onOpenSettings: { [weak self] in
                self?.hide(restoreFocus: false)
                self?.controller.onOpenSettings?()
            }
        )
        p.contentView = NSHostingView(rootView: root)
        p.setFrame(frame, display: true)
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    func hide(restoreFocus: Bool = false) {
        panel?.orderOut(nil)
        if restoreFocus, let prev = previousApp, !prev.isTerminated {
            prev.activate()
        }
    }

    /// H2: Restores focus to the previous app and waits up to 200 ms for macOS activation
    /// before dispatching the turn so AX capture and Excluded Apps see the real target app.
    private func submitRestoringPreviousApp(_ text: String) {
        let target = previousApp
        panel?.orderOut(nil)
        if let target, !target.isTerminated {
            target.activate()
            Task { @MainActor [weak self] in
                for _ in 0..<10 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                self?.controller.submitUserRequest(text)
            }
        } else {
            controller.submitUserRequest(text)
        }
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
