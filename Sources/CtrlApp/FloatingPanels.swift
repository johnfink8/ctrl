import AppKit
import CtrlCore
import QuartzCore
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

        // When the Answer Feed is open, NEVER collapse or wipe it for transient listening/acting states.
        // Render transient status inline above the auto-scrolling feed instead.
        let feedEntries = controller.answerDeck.visibleEntries
        if !feedEntries.isEmpty {
            nextLayout = .answer
            let hasStatusBanner = (state != .idle) || !controller.core.queuedPreview.isEmpty
            let screenHeight = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
            size = Self.measureFeedSize(for: feedEntries, hasStatusBanner: hasStatusBanner, screenHeight: screenHeight)
            dismissOnClickAway = !controller.core.isTurnRunning && !controller.isCapturingVoice
        } else {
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
            case .listening, .thinking, .acting, .error, .rejected:
                nextLayout = .edgePill
                size = CGSize(width: 340, height: 34)
                dismissOnClickAway = false
            }
        }

        // Fast path: same layout & size already visible — @Observable SwiftUI updates in place with zero AppKit churn!
        if currentLayout == nextLayout, let p = panel, p.isVisible {
            if dismissOnClickAway {
                if clickOutsideMonitor == nil { installClickMonitor(for: p) }
            } else {
                removeClickMonitor()
            }
            let dw = abs(size.width - lastAppliedSize.width)
            let dh = abs(size.height - lastAppliedSize.height)
            if dw < 6 && dh < 6 {
                return
            }
            // Grow synchronously during streaming so text NEVER outruns the panel or triggers ScrollView bounce;
            // animate smoothly upward ONLY when shrinking (as older read blocks expire).
            let isShrinking = size.height < lastAppliedSize.height - 4
            resizeKeepingTopEdge(panel: p, to: size, animated: nextLayout == .answer && isShrinking)
            lastAppliedSize = size
            return
        }

        let wasAnswer = (currentLayout == .answer)
        currentLayout = nextLayout
        lastAppliedSize = size
        if wasAnswer, let p = panel, p.isVisible {
            // Smoothly shrink the panel up into the compact Live/edge pill instead of snapping!
            resizeKeepingTopEdge(panel: p, to: size, animated: true)
            if dismissOnClickAway {
                installClickMonitor(for: p)
            } else {
                removeClickMonitor()
            }
            return
        }
        show(width: size.width, height: size.height, dismissOnClickAway: dismissOnClickAway)
    }

    /// Compact, content-hugging height for the reading-paced auto-shrinking Answer Feed.
    /// Capped at 320pt (~36% of screen height) with generous buffer so short/medium replies never
    /// clip or flash a scrollbar while streaming.
    private static func measureFeedSize(for entries: [AnswerEntry], hasStatusBanner: Bool, screenHeight: CGFloat) -> CGSize {
        let width: CGFloat = 430
        let contentWidth = width - 28 // horizontal padding + minor font-metric headroom
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.5
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5),
            .paragraphStyle: para,
        ]
        var totalTextHeight: CGFloat = 0
        for (idx, entry) in entries.enumerated() {
            let rect = (entry.text as NSString).boundingRect(
                with: CGSize(width: contentWidth, height: 1800),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            totalTextHeight += ceil(rect.height) + 4
            if idx + 1 < entries.count {
                totalTextHeight += 12
            }
        }
        let chrome: CGFloat = hasStatusBanner ? 76 : 50
        let maxH = min(320, max(200, floor(screenHeight * 0.36)))
        let desired = totalTextHeight + chrome
        let clamped = min(max(desired, hasStatusBanner ? 92 : 68), maxH)
        return CGSize(width: width, height: clamped)
    }

    private func resizeKeepingTopEdge(panel: NonActivatingPanel, to size: CGSize, animated: Bool = false) {
        let cur = panel.frame
        let newOrigin = NSPoint(x: cur.midX - size.width / 2, y: cur.maxY - size.height)
        let nextFrame = NSRect(origin: newOrigin, size: size)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(nextFrame, display: true)
            }
        } else {
            hostingView?.frame = NSRect(origin: .zero, size: size)
            panel.setFrame(nextFrame, display: true)
        }
    }

    func hide() {
        let wasAnswer = (currentLayout == .answer)
        currentLayout = .hidden
        lastAppliedSize = .zero
        removeClickMonitor()
        guard let p = panel, p.isVisible else { return }
        if wasAnswer {
            let cur = p.frame
            let shrunk = NSRect(x: cur.midX - 110, y: cur.maxY - 22, width: 220, height: 22)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                ctx.allowsImplicitAnimation = true
                p.animator().setFrame(shrunk, display: true)
                p.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.currentLayout == .hidden else { return }
                    self.panel?.orderOut(nil)
                    self.panel?.alphaValue = 1.0
                }
            })
        } else {
            p.orderOut(nil)
        }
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

        p.alphaValue = 1.0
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
            if !controller.answerDeck.visibleEntries.isEmpty {
                AnswerCardView(controller: controller)
            } else {
                switch controller.hudState {
                case .idle:
                    if controller.isLiveListening {
                        LiveArmedPillView(controller: controller)
                    } else {
                        EmptyView()
                    }
                case .listening, .thinking, .acting, .error, .rejected:
                    EdgePillView(controller: controller)
                }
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
            case .rejected:
                RejectedLabel(size: 13)
            case .idle:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(controller.hudState == .rejected ? AnyShapeStyle(.red) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                isThinking ? Color.purple.opacity(0.45) : Color.primary.opacity(0.12),
                lineWidth: isThinking ? 1.0 : 0.5
            )
        )
    }
}

/// Shown for a moment, on red, when ctrl stops listening because of a shortcut.
private struct RejectedLabel: View {
    let size: CGFloat

    var body: some View {
        Text("Not listening")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(.white)
    }
}

struct AnswerCardView: View {
    let controller: AppController

    private var dotColor: Color {
        if controller.isLiveListening {
            return controller.isLivePaused ? .orange : .green
        }
        return .accentColor
    }

    private var hasInlineStatus: Bool {
        controller.hudState != .idle || !controller.core.queuedPreview.isEmpty
    }

    private var isAnyStreaming: Bool {
        controller.answerDeck.visibleEntries.contains(where: \.isStreaming)
    }

    var body: some View {
        let entries = controller.answerDeck.visibleEntries
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                // Zero-click ambient header — passive status only (dismiss hands-free via "hide control" or Esc).
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Text("ctrl")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    if isAnyStreaming {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer(minLength: 4)
                    if controller.isLiveListening {
                        Text(controller.isLivePaused ? "Paused" : "Live")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                // Inline live status strip so follow-up speech / thinking / acting never hides the feed.
                if hasInlineStatus {
                    inlineStatusStrip
                }

                Divider()
                    .opacity(0.35)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                                let isLatestTurn = (entry.turnID == entries.last?.turnID)
                                let isNextDifferentTurn = (idx + 1 < entries.count) && (entries[idx + 1].turnID != entry.turnID)
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(Array(entry.text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                                        if line.trimmingCharacters(in: .whitespaces).isEmpty {
                                            Spacer().frame(height: 3)
                                        } else {
                                            Text(Self.markdownAttributed(line))
                                                .font(.system(size: 12.5))
                                                .lineSpacing(2.5)
                                                .foregroundStyle(isLatestTurn ? .primary : .secondary)
                                                .textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                }
                                // Render new/streamed text immediately with zero drift or fade;
                                // only glide upward when an already-read top block expires.
                                .transition(.asymmetric(
                                    insertion: .identity,
                                    removal: .opacity.combined(with: .move(edge: .top))
                                ))
                                if isNextDifferentTurn {
                                    Divider().opacity(0.25)
                                }
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("feed-bottom")
                        }
                        .animation(.easeInOut(duration: 0.28), value: entries.map(\.id))
                    }
                    // Stay strictly top-anchored while streaming a reply (even across paragraphs);
                    // only nudge to the newest reply when a brand-new turn appends below an older one.
                    .onChange(of: entries.last?.turnID) { oldTurn, newTurn in
                        if oldTurn != nil && newTurn != nil && oldTurn != newTurn {
                            proxy.scrollTo("feed-bottom", anchor: .bottom)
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
            .onHover { hovering in
                controller.setHUDHovered(hovering)
            }
        }
    }

    @ViewBuilder
    private var inlineStatusStrip: some View {
        HStack(spacing: 6) {
            switch controller.hudState {
            case .listening(let transcript, let level, let liveMode):
                Circle()
                    .fill(liveMode ? Color.green : Color.accentColor)
                    .frame(width: 7, height: 7)
                    .scaleEffect(1.0 + CGFloat(level) * 0.4)
                Text(transcript.isEmpty ? "Listening…" : transcript)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(.secondary)
            case .thinking(let status):
                Image(systemName: "brain")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.purple)
                ProgressView().controlSize(.mini)
                Text(status)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
            case .acting(let status):
                ProgressView().controlSize(.mini)
                Text(status)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
            case .error(let msg):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                Text(msg)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.orange)
            case .rejected:
                RejectedLabel(size: 11.5)
            case .idle:
                EmptyView()
            }
            if !controller.core.queuedPreview.isEmpty {
                Spacer(minLength: 4)
                Text("Queued: \(controller.core.queuedPreview)")
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            controller.hudState == .rejected ? Color.red : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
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
