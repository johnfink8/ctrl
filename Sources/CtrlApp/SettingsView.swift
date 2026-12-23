import AppKit
import AVFoundation
import CtrlCore
import CtrlInference
import CtrlSystem
import SwiftUI

/// Comprehensive 4-pane native macOS Settings window controlling EVERYTHING in `ctrl`.
/// Uses a standard macOS System Settings sidebar + grouped Form layout (avoids macOS 26 TabView overflow).
struct SettingsRootView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case server = "Server"
        case voice = "Interaction & Voice"
        case safety = "Safety & Permissions"
        case memory = "Memory & System"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .server: return "server.rack"
            case .voice: return "waveform"
            case .safety: return "shield"
            case .memory: return "brain"
            }
        }
    }

    let controller: AppController
    @Binding var selection: Pane

    var body: some View {
        HStack(spacing: 0) {
            List(Pane.allCases, selection: $selection) { pane in
                HStack {
                    Label(pane.rawValue, systemImage: pane.icon)
                    if pane == .safety && controller.needsRequiredPermissions {
                        Spacer()
                        Circle().fill(.orange).frame(width: 7, height: 7)
                    }
                }
                .tag(pane)
            }
            .listStyle(.sidebar)
            .frame(width: 205)

            Divider()

            Group {
                switch selection {
                case .server: ServerSettingsPane(controller: controller)
                case .voice: InteractionSettingsPane(controller: controller)
                case .safety: SafetySettingsPane(controller: controller)
                case .memory: MemorySettingsPane(controller: controller)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 520)
        .onAppear {
            controller.refreshPermissionsAndDevices()
            controller.reloadMemorySnapshots()
        }
    }
}

// MARK: - 1. Server Pane

private struct ServerSettingsPane: View {
    let controller: AppController
    @State private var urlDraft: String = ""
    @State private var urlValidationError: String?
    @State private var sttModelDraft: String = ""

    private func commitServerURL() {
        let trimmed = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: trimmed), (u.scheme == "http" || u.scheme == "https"), u.host != nil else {
            urlValidationError = "Enter a valid http:// or https:// URL"
            return
        }
        urlValidationError = nil
        if u != controller.config.serverBaseURL {
            controller.applyConfig { $0.serverBaseURL = u }
        } else {
            Task { await controller.discoverAndWarmUp() }
        }
    }

    var body: some View {
        Form {
            Section("Inference Server (OpenAI-Compatible)") {
                HStack {
                    TextField("Base URL", text: $urlDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitServerURL() }
                    Button {
                        commitServerURL()
                    } label: {
                        if controller.isDiscoveringModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Connect")
                        }
                    }
                    .disabled(controller.isDiscoveringModels)
                }
                if let urlValidationError {
                    Text(urlValidationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("Status") {
                    HStack(alignment: .top, spacing: 6) {
                        Circle()
                            .fill(controller.isServerReachable ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                            .padding(.top, 4)
                        Text(controller.serverStatusText)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Picker("Chat / Vision Model", selection: Binding(
                    get: { controller.config.modelID },
                    set: { id in controller.applyConfig { $0.modelID = id } }
                )) {
                    let ids = Set([controller.config.modelID] + controller.discoveredModels.map(\.id)).sorted()
                    ForEach(ids, id: \.self) { id in
                        Text(id).tag(id)
                    }
                }

                Picker("Thinking Mode", selection: Binding(
                    get: { controller.config.thinkingMode },
                    set: { m in controller.applyConfig { $0.thinkingMode = m } }
                )) {
                    Text("Always On (Recommended)").tag(ThinkingMode.on)
                    Text("Escalate on complex / stuck").tag(ThinkingMode.escalate)
                    Text("Off (Fastest)").tag(ThinkingMode.off)
                }

                Picker("Visual Coordinates", selection: Binding(
                    get: { controller.config.coordinateSpace },
                    set: { c in controller.applyConfig { $0.coordinateSpace = c } }
                )) {
                    Text("norm1000 (0..1000 normalized)").tag(CoordinateSpace.norm1000)
                    Text("Raw Pixels").tag(CoordinateSpace.pixels)
                }
            }

            Section("Speech-to-Text Backend") {
                Picker("STT Provider", selection: Binding(
                    get: { controller.config.sttBackend },
                    set: { b in controller.applyConfig { $0.sttBackend = b } }
                )) {
                    ForEach(STTBackendChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }

                if controller.config.sttBackend == .appleDictation {
                    let selectedID = controller.config.sttLocaleIdentifier
                    let localeOptions: [STTLocaleOption] = {
                        var list = controller.availableSTTLocaleOptions
                        if !list.contains(where: { $0.identifier == selectedID }) {
                            let label = Locale.current.localizedString(forIdentifier: selectedID) ?? selectedID
                            list.insert(STTLocaleOption(identifier: selectedID, displayName: label), at: 0)
                        }
                        return list
                    }()
                    Picker("Dictation Language", selection: Binding(
                        get: { controller.config.sttLocaleIdentifier },
                        set: { id in controller.applyConfig { $0.sttLocaleIdentifier = id } }
                    )) {
                        ForEach(localeOptions) { opt in
                            Text(opt.displayName).tag(opt.identifier)
                        }
                    }
                    if let status = controller.sttLocaleStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    TextField("Server STT Model", text: $sttModelDraft)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: sttModelDraft) { _, next in
                            let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty { controller.applyConfig { $0.sttModelID = clean } }
                        }
                }
            }

            Section("Timeouts") {
                Stepper(
                    "Action TTFT Timeout: \(Int(controller.config.actionTimeoutSeconds)) s",
                    value: Binding(
                        get: { Int(controller.config.actionTimeoutSeconds) },
                        set: { v in controller.applyConfig { $0.actionTimeoutSeconds = TimeInterval(v) } }
                    ),
                    in: 5...60,
                    step: 5
                )
                Stepper(
                    "Vision / Escalation Timeout: \(Int(controller.config.visionTimeoutSeconds)) s",
                    value: Binding(
                        get: { Int(controller.config.visionTimeoutSeconds) },
                        set: { v in controller.applyConfig { $0.visionTimeoutSeconds = TimeInterval(v) } }
                    ),
                    in: 15...180,
                    step: 15
                )
            }
        }
        .formStyle(.grouped)
        .onAppear {
            urlDraft = controller.config.serverBaseURL.absoluteString
            sttModelDraft = controller.config.sttModelID
        }
    }
}

// MARK: - 2. Interaction & Voice Pane

private struct InteractionSettingsPane: View {
    let controller: AppController
    @State private var customPTTDraft = ""
    @State private var commandBarDraft = ""
    @State private var ttsURLDraft = ""
    @State private var ttsModelDraft = ""
    @State private var ttsVoiceDraft = ""
    @State private var shortcutError: String?

    /// M3: Global shortcuts MUST include at least one modifier key so bare letters (e.g. `o`)
    /// never hijack normal typing while the user edits the field.
    private static func isValidGlobalShortcut(_ combo: String) -> Bool {
        guard let keys = Keys.parseCombo(combo) else { return false }
        let hasModifier = keys.contains(where: Keys.isModifier)
        let hasMainKey = keys.contains(where: { !Keys.isModifier($0) })
        return hasModifier && hasMainKey
    }

    private func commitCustomPTT() {
        let trimmed = customPTTDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidGlobalShortcut(trimmed) else {
            shortcutError = "Shortcut must include a modifier + key (e.g. option+ctrl+space)"
            return
        }
        shortcutError = nil
        controller.applyConfig { $0.pushToTalkTrigger = .customCombo(trimmed) }
    }

    private func commitCommandBarShortcut() {
        let trimmed = commandBarDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidGlobalShortcut(trimmed) else {
            shortcutError = "Command Bar shortcut must include a modifier + key (e.g. option+space)"
            return
        }
        shortcutError = nil
        controller.applyConfig { $0.commandBarShortcut = trimmed }
    }

    private enum PTTChoice: String, CaseIterable, Identifiable {
        case controlKey = "⌃ Control (Left or Right)"
        case leftControl = "Left Control (⌃)"
        case rightControl = "Right Control (⌃)"
        case rightOption = "Right Option (⌥)"
        case fnKey = "Fn / Globe"
        case custom = "Custom Key Combo…"
        var id: String { rawValue }
    }

    private var selectedPTTChoice: PTTChoice {
        switch controller.config.pushToTalkTrigger {
        case .controlKey: return .controlKey
        case .leftControl: return .leftControl
        case .rightControl: return .rightControl
        case .rightOption: return .rightOption
        case .fnKey: return .fnKey
        case .customCombo: return .custom
        }
    }

    var body: some View {
        Form {
            Section("Push-to-Talk & Shortcuts") {
                Picker("Push-to-Talk Key", selection: Binding(
                    get: { selectedPTTChoice },
                    set: { choice in
                        switch choice {
                        case .controlKey: controller.applyConfig { $0.pushToTalkTrigger = .controlKey }
                        case .leftControl: controller.applyConfig { $0.pushToTalkTrigger = .leftControl }
                        case .rightControl: controller.applyConfig { $0.pushToTalkTrigger = .rightControl }
                        case .rightOption: controller.applyConfig { $0.pushToTalkTrigger = .rightOption }
                        case .fnKey: controller.applyConfig { $0.pushToTalkTrigger = .fnKey }
                        case .custom:
                            let combo = Self.isValidGlobalShortcut(customPTTDraft) ? customPTTDraft : "option+ctrl+space"
                            customPTTDraft = combo
                            controller.applyConfig { $0.pushToTalkTrigger = .customCombo(combo) }
                        }
                    }
                )) {
                    ForEach(PTTChoice.allCases) { c in
                        Text(c.rawValue).tag(c)
                    }
                }

                if selectedPTTChoice == .custom {
                    HStack {
                        TextField("Custom Combo (e.g. option+ctrl+space)", text: $customPTTDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitCustomPTT() }
                        Button("Apply") { commitCustomPTT() }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Modifier Hold Threshold")
                            Spacer()
                            Text("\(controller.config.modifierHoldThresholdMs) ms")
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(controller.config.modifierHoldThresholdMs) },
                                set: { v in controller.applyConfig { $0.modifierHoldThresholdMs = Int(v.rounded()) } }
                            ),
                            in: 80...400,
                            step: 10
                        )
                        Text("Prevents Ctrl+C, Ctrl+R, and Ctrl+Click shortcuts from triggering voice input.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    TextField("Command Bar Shortcut", text: $commandBarDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitCommandBarShortcut() }
                    Button("Apply") { commitCommandBarShortcut() }
                }
                if let shortcutError {
                    Text(shortcutError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Microphone & Hands-Free Live Mode") {
                HStack {
                    Picker("Microphone", selection: Binding(
                        get: { controller.config.microphoneDeviceUID ?? "" },
                        set: { uid in
                            controller.applyConfig {
                                $0.microphoneDeviceUID = uid.isEmpty ? nil : uid
                                $0.microphoneDeviceID = uid.isEmpty ? nil : AudioDeviceCatalog.deviceID(forUID: uid)
                            }
                        }
                    )) {
                        Text("System Default").tag("")
                        ForEach(controller.availableMicrophones) { dev in
                            Text(dev.isDefault ? "\(dev.name) (Default)" : dev.name).tag(dev.uid)
                        }
                    }
                    Button("Refresh") {
                        controller.refreshPermissionsAndDevices()
                    }
                }
                if let micStatus = controller.micStatus {
                    Text(micStatus)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Toggle("Enable Hands-Free Live Listening (Local EOS VAD)", isOn: Binding(
                    get: { controller.config.liveVADEnabled },
                    set: { on in controller.applyConfig { $0.liveVADEnabled = on } }
                ))

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("VAD Sensitivity")
                        Spacer()
                        Text(String(format: "%.0f%%", controller.config.vadSensitivity * 100))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { controller.config.vadSensitivity },
                            set: { v in controller.applyConfig { $0.vadSensitivity = v } }
                        ),
                        in: 0.1...1.0,
                        step: 0.05
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Stepper(
                        "End-of-Speech Base Pause: \(controller.config.vadSilenceMs) ms",
                        value: Binding(
                            get: { controller.config.vadSilenceMs },
                            set: { v in controller.applyConfig { $0.vadSilenceMs = v } }
                        ),
                        in: 300...1500,
                        step: 50
                    )
                    let probeEOS = LocalEOSDetector(sensitivity: controller.config.vadSensitivity, silenceTimeoutMs: controller.config.vadSilenceMs)
                    let shortMs = Int((probeEOS.adaptiveSilenceTimeout(forActiveSpeechSeconds: 1.0) * 1000).rounded())
                    let medMs = Int((probeEOS.adaptiveSilenceTimeout(forActiveSpeechSeconds: 3.0) * 1000).rounded())
                    let longSec = probeEOS.adaptiveSilenceTimeout(forActiveSpeechSeconds: 10.0)
                    Text(String(format: "Adaptive pause: ~%d ms short commands → %d ms medium → %.1f s long dictation.", shortMs, medMs, longSec))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Spoken Output (Text-to-Speech)") {
                Toggle("Speak Replies Aloud", isOn: Binding(
                    get: { controller.config.ttsEnabled },
                    set: { on in controller.applyConfig { $0.ttsEnabled = on } }
                ))

                if controller.config.ttsEnabled {
                    Picker("TTS Engine", selection: Binding(
                        get: { controller.config.ttsBackend },
                        set: { b in controller.applyConfig { $0.ttsBackend = b } }
                    )) {
                        ForEach(TTSBackendChoice.allCases, id: \.self) { choice in
                            Text(choice.displayName).tag(choice)
                        }
                    }

                    if controller.config.ttsBackend == .pocketTTS {
                        Picker("Model", selection: Binding(
                            get: { controller.config.ttsPocketLanguage },
                            set: { lang in controller.applyConfig { $0.ttsPocketLanguage = lang } }
                        )) {
                            ForEach(PocketTTSVariant.all) { variant in
                                Text(variant.label).tag(variant.language)
                            }
                        }
                        HStack {
                            Picker("Voice", selection: Binding(
                                get: { controller.config.ttsPocketVoice },
                                set: { v in controller.applyConfig { $0.ttsPocketVoice = v } }
                            )) {
                                ForEach(SpeechSpeaker.pocketTTSVoices, id: \.self) { v in
                                    Text(v.capitalized).tag(v)
                                }
                            }
                            Button("Test") {
                                controller.testTTSVoice()
                            }
                        }
                        if let status = controller.ttsStatus {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if controller.config.ttsBackend == .appleSystem {
                        HStack {
                            Picker("Voice", selection: Binding(
                                get: { controller.config.ttsVoiceIdentifier ?? "" },
                                set: { id in controller.applyConfig { $0.ttsVoiceIdentifier = id.isEmpty ? nil : id } }
                            )) {
                                Text("Auto (Best Installed)").tag("")
                                ForEach(controller.availableTTSVoices) { v in
                                    Text(v.displayName).tag(v.identifier)
                                }
                            }
                            Button("Test") {
                                controller.testTTSVoice()
                            }
                        }
                        if !controller.availableTTSVoices.contains(where: { $0.qualityRank >= 2 }) {
                            Text("Tip: Download Premium or Enhanced voices in System Settings → Accessibility → Read & Speak → Voices for much more natural speech.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HStack {
                            TextField("TTS Server Base URL (blank = inference server)", text: $ttsURLDraft)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { commitTTSServerURL() }
                            Button("Apply") { commitTTSServerURL() }
                            Button("Test") { controller.testTTSVoice() }
                        }
                        HStack {
                            TextField("Model (e.g. kokoro)", text: $ttsModelDraft)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: ttsModelDraft) { _, next in
                                    let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !clean.isEmpty { controller.applyConfig { $0.ttsServerModel = clean } }
                                }
                            TextField("Voice (e.g. af_heart)", text: $ttsVoiceDraft)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: ttsVoiceDraft) { _, next in
                                    let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !clean.isEmpty { controller.applyConfig { $0.ttsServerVoice = clean } }
                                }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Speaking Rate")
                            Spacer()
                            Text(String(format: "%.2f×", controller.config.ttsRate))
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { controller.config.ttsRate },
                                set: { v in controller.applyConfig { $0.ttsRate = v } }
                            ),
                            in: 0.75...1.65,
                            step: 0.05
                        )
                    }

                    Toggle("Also show floating text panel", isOn: Binding(
                        get: { controller.config.showAnswerPanelWithTTS },
                        set: { on in controller.applyConfig { $0.showAnswerPanelWithTTS = on } }
                    ))

                    Text("Start speaking anytime in Live Mode to interrupt and barge in (with macOS echo cancellation). Hold ⌃ Control or press Esc to interrupt manually.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            commandBarDraft = controller.config.commandBarShortcut
            ttsURLDraft = controller.config.ttsServerURL?.absoluteString ?? ""
            ttsModelDraft = controller.config.ttsServerModel
            ttsVoiceDraft = controller.config.ttsServerVoice
            if case .customCombo(let c) = controller.config.pushToTalkTrigger {
                customPTTDraft = c
            }
        }
    }

    private func commitTTSServerURL() {
        let trimmed = ttsURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            controller.applyConfig { $0.ttsServerURL = nil }
            return
        }
        if let u = URL(string: trimmed), (u.scheme == "http" || u.scheme == "https"), u.host != nil {
            controller.applyConfig { $0.ttsServerURL = u }
        }
    }
}

// MARK: - 3. Safety & Permissions Pane

private struct SafetySettingsPane: View {
    let controller: AppController
    @State private var newExcludedBundle = ""
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section("macOS Permissions") {
                permissionRow(
                    title: "Accessibility",
                    subtitle: "Required for ⌃ Control Push-to-Talk, hotkeys, and reading/clicking UI controls.",
                    granted: controller.hasAccessibility,
                    requestTitle: "Prompt",
                    onRequest: {
                        // Registers ctrl in the Accessibility list and pops macOS's native prompt.
                        _ = AXPermission.check(prompt: true)
                    },
                    onOpenSettings: {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                )

                permissionRow(
                    title: "Microphone",
                    subtitle: "Required for local on-device voice commands.",
                    granted: controller.micPermission == .authorized,
                    requestTitle: controller.micPermission == .notDetermined ? "Grant Access" : nil,
                    onRequest: {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            Task { @MainActor in controller.refreshPermissionsAndDevices() }
                        }
                    },
                    onOpenSettings: {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
                    }
                )

                permissionRow(
                    title: "Screen Recording",
                    subtitle: "Used on demand for visual queries, canvas/image apps, and screenshots.",
                    granted: controller.hasScreenRecording,
                    requestTitle: "Register & Prompt",
                    onRequest: {
                        // Must call CGRequestScreenCaptureAccess() so macOS adds ctrl to the Screen Recording list!
                        _ = ScreenCapturer.requestPermission()
                        controller.refreshPermissionsAndDevices()
                    },
                    onOpenSettings: {
                        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    }
                )

                LabeledContent("Global Hotkey Tap (⌃ Control)") {
                    Text(controller.hotkeysActive ? "Active" : (controller.hotkeysError ?? "Waiting for Accessibility…"))
                        .foregroundStyle(controller.hotkeysActive ? .green : .orange)
                }

                Text("Permission status updates automatically every 1.5 s while this pane is open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Takeover & Safety Policy") {
                Picker("Pointer Takeover Sensitivity", selection: Binding(
                    get: { controller.config.pointerTolerance },
                    set: { t in controller.applyConfig { $0.pointerTolerance = t } }
                )) {
                    Text("Sensitive (smallest move yields)").tag(PointerTolerance.sensitive)
                    Text("Standard").tag(PointerTolerance.standard)
                    Text("Assistive (ignores minor drift)").tag(PointerTolerance.assistive)
                }

                Text("Excluded Apps, password fields, system lock/logout chords, and URL secret leaks are blocked silently. Moving your mouse, typing, or pressing Esc twice interrupts ctrl immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Excluded Apps (Never Read or Controlled)") {
                ForEach(controller.config.excludedBundleIDs, id: \.self) { bid in
                    HStack {
                        Text(bid).font(.system(.body, design: .monospaced))
                        Spacer()
                        Button(role: .destructive) {
                            controller.applyConfig { $0.excludedBundleIDs.removeAll { $0 == bid } }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    TextField("Add bundle ID (e.g. com.example.vault)", text: $newExcludedBundle)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let clean = newExcludedBundle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        controller.applyConfig {
                            if !$0.excludedBundleIDs.contains(clean) { $0.excludedBundleIDs.append(clean) }
                        }
                        newExcludedBundle = ""
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            controller.refreshPermissionsAndDevices()
            pollTask?.cancel()
            pollTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard !Task.isCancelled else { break }
                    await MainActor.run { controller.refreshPermissionsAndDevices() }
                }
            }
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    @ViewBuilder
    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        requestTitle: String?,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Granted").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    if let requestTitle {
                        Button(requestTitle, action: onRequest)
                            .controlSize(.small)
                    }
                    Button("System Settings", action: onOpenSettings)
                        .controlSize(.small)
                }
            }
        }
    }

    private func openSystemSettings(_ urlString: String) {
        if let u = URL(string: urlString) {
            NSWorkspace.shared.open(u)
        }
    }
}

// MARK: - 4. Memory & System Pane

private struct MemorySettingsPane: View {
    let controller: AppController
    @State private var profileDraft = ""
    @State private var newHotword = ""
    @State private var historyQuery = ""

    var body: some View {
        Form {
            Section("User Profile (Cached Zone 1 — Stored in SQLite)") {
                TextEditor(text: $profileDraft)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 80)
                    .onChange(of: profileDraft) { _, next in
                        controller.saveProfile(next)
                    }
                HStack {
                    Text("Live-saved to SQLite. Start a New Thread to refresh cached Zone 1.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply to New Thread") {
                        Task { await controller.resetThreadAndWarmUp() }
                    }
                    .controlSize(.small)
                }
            }

            if !controller.pendingSkills.isEmpty {
                Section("Pending Skill Approvals (\(controller.pendingSkills.count))") {
                    Text("Drafted after reading screen/app content — review before activating (or say \"save it\" / \"discard\" hands-free).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(controller.pendingSkills, id: \.document.metadata.name) { pending in
                        let meta = pending.document.metadata
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(meta.name)
                                        .font(.system(.body, design: .monospaced).weight(.medium))
                                    Text("pending")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.2), in: Capsule())
                                    if !meta.bundleIDs.isEmpty {
                                        Text(meta.bundleIDs.joined(separator: ", "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(meta.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                controller.openSkillFile(meta)
                            } label: {
                                Image(systemName: "doc.text")
                            }
                            .buttonStyle(.plain)
                            .help("Inspect pending markdown draft")
                            Button("Approve") {
                                controller.approvePendingSkill(name: meta.name)
                            }
                            .controlSize(.small)
                            Button("Discard", role: .destructive) {
                                controller.rejectPendingSkill(name: meta.name)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Skills (~/.ctrl/skills/ — \(controller.skills.count) indexed)") {
                HStack {
                    Text("Preference skills load directly into Zone 1; app & workflow skills load on demand. Start a New Thread to refresh cached Zone 1 after editing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { controller.reloadSkills() }
                        .controlSize(.small)
                    Button("Open Folder") { controller.openSkillsFolder() }
                        .controlSize(.small)
                    Button("Apply to New Thread") {
                        Task { await controller.resetThreadAndWarmUp() }
                    }
                    .controlSize(.small)
                }

                if !controller.skillDiagnostics.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.skillDiagnostics, id: \.self) { diag in
                            Label(diag, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if controller.skills.isEmpty {
                    Text("No skills found yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(controller.skills, id: \.name) { skill in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(skill.name)
                                    .font(.system(.body, design: .monospaced).weight(.medium))
                                Text(skill.category.rawValue)
                                    .font(.caption2)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                                if !skill.bundleIDs.isEmpty {
                                    Text(skill.bundleIDs.joined(separator: ", "))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(skill.description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            controller.openSkillFile(skill)
                        } label: {
                            Image(systemName: "doc.text")
                        }
                        .buttonStyle(.plain)
                        .help("Open markdown file")
                        Button(role: .destructive) {
                            controller.deleteSkill(name: skill.name)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .help("Delete skill (backs up to .history/\(skill.name)/)")
                    }
                }
            }

            if !controller.legacyAppRules.isEmpty {
                Section("Unmigrated Legacy SQLite Rules (\(controller.legacyAppRules.count))") {
                    HStack {
                        Text("These older rules could not be migrated automatically.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Retry Migration") { controller.retryLegacyMigration() }
                            .controlSize(.small)
                    }
                    ForEach(controller.legacyAppRules, id: \.id) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.ruleText)
                                Text(rule.bundleID ?? "Global")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                controller.deleteLegacyRule(id: rule.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Section("STT Hotwords (\(controller.hotwords.count) stored, top 95 active)") {
                HStack {
                    TextField("Add custom term (e.g. app names, acronyms)", text: $newHotword)
                        .textFieldStyle(.roundedBorder)
                    Button("Pin Term") {
                        controller.addHotword(term: newHotword, pinned: true)
                        newHotword = ""
                    }
                }
                ForEach(controller.hotwords.prefix(15), id: \.term) { hw in
                    HStack {
                        Text(hw.term).font(.system(.body, design: .monospaced))
                        Text("(\(hw.source), \(hw.hits))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            controller.togglePinHotword(hw)
                        } label: {
                            Image(systemName: hw.pinned ? "pin.fill" : "pin")
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            controller.deleteHotword(term: hw.term)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Episodic History Search (SQLite FTS5 — \(controller.historyResults.count) shown)") {
                HStack {
                    TextField("Filter past sessions (leave blank for most recent)…", text: $historyQuery)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: historyQuery) { _, q in controller.searchHistory(q) }
                }
                if controller.historyResults.isEmpty {
                    Text(historyQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "No past session summaries recorded yet."
                        : "No matching session summaries.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(controller.historyResults.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.summary)
                        HStack(spacing: 8) {
                            Text(Date(timeIntervalSince1970: entry.createdAt), format: .dateTime.month().day().hour().minute())
                            if !entry.apps.isEmpty {
                                Text("• \(entry.apps)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            Section("System Inventory Snapshot") {
                Text(controller.inventory.formattedPromptBlock())
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            profileDraft = controller.profileText
            controller.reloadMemorySnapshots()
        }
    }
}
