import AppKit
import AVFoundation
import CtrlAudio
import CtrlCore
import CtrlLink
import CtrlSystem
import CtrlTTS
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
            controller.edit(.reload)
        }
    }
}

// MARK: - 1. Server Pane

private struct ServerSettingsPane: View {
    let controller: AppController
    @State private var urlDraft: String = ""
    @State private var urlValidationError: String?
    @State private var apiKeyDraft: String = ""
    @State private var modelDraft: String = ""
    @State private var sttURLDraft: String = ""
    @State private var sttURLValidationError: String?
    @State private var sttAPIKeyDraft: String = ""
    @State private var sttModelDraft: String = ""

    private func commitServerConnection() {
        let trimmedURL = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: trimmedURL), (u.scheme == "http" || u.scheme == "https"), u.host != nil else {
            urlValidationError = "Enter a valid http:// or https:// URL"
            return
        }
        urlValidationError = nil

        let trimmedKey = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelDraft
        Task {
            let saved = await controller.connect(to: u, modelID: model, newKey: trimmedKey.isEmpty ? nil : trimmedKey)
            if saved && !trimmedKey.isEmpty { apiKeyDraft = "" }
        }
    }

    private func commitModelDraft() {
        let clean = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean != controller.config.modelID {
            controller.applyConfig { $0.modelID = clean }
        }
    }

    private var statusDotColor: Color {
        switch controller.core.connection {
        case .ready: return .green
        case .connecting: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }

    @discardableResult
    private func commitSTTServerURL() -> Bool {
        let trimmed = sttURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmed)
        guard trimmed.isEmpty || url.flatMap(APIEndpointAuth.origin) != nil else {
            sttURLValidationError = "Enter a valid http:// or https:// URL, or leave blank to reuse the inference server"
            return false
        }
        sttURLValidationError = nil
        controller.applyConfig { $0.sttServerURL = trimmed.isEmpty ? nil : url }
        return true
    }

    /// Applies the URL first, so the key is saved for the server on screen.
    private func saveSTTAPIKey() {
        let clean = sttAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty, commitSTTServerURL(), controller.setSTTKey(clean) {
            sttAPIKeyDraft = ""
        }
    }

    var body: some View {
        Form {
            CoreSettingsSection(controller: controller)

            Section("Inference API") {
                Picker("Protocol", selection: Binding(
                    get: { controller.config.apiProtocol },
                    set: { proto in controller.applyConfig { $0.apiProtocol = proto } }
                )) {
                    ForEach(APIProtocol.allCases, id: \.self) { proto in
                        Text(proto.displayName).tag(proto)
                    }
                }

                LabeledContent("Base URL") {
                    HStack(spacing: 8) {
                        TextField("", text: $urlDraft, prompt: Text("http://localhost:8080/v1"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitServerConnection() }
                        Menu("Presets") {
                            ForEach(APIProviderPreset.all) { preset in
                                Button(preset.name) {
                                    urlDraft = preset.baseURL.absoluteString
                                    urlValidationError = nil
                                    controller.applyProviderPreset(preset)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        Button {
                            commitServerConnection()
                        } label: {
                            ZStack {
                                Text("Connect")
                                    .opacity(controller.core.isCheckingServer ? 0 : 1)
                                if controller.core.isCheckingServer {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                        }
                        .disabled(controller.core.isCheckingServer)
                    }
                }
                if let urlValidationError {
                    Text(urlValidationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("API Key") {
                    HStack(spacing: 8) {
                        SecureField(
                            "",
                            text: $apiKeyDraft,
                            prompt: Text(
                                controller.core.hasInferenceKey
                                    ? "Saved for this server (type to replace)"
                                    : "Optional — saved in Keychain for this server"
                            )
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitServerConnection() }
                        Button("Save") { commitServerConnection() }
                            .disabled(apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Clear", role: .destructive) {
                            apiKeyDraft = ""
                            Task { await controller.setKey(.inference, nil) }
                        }
                        .disabled(!controller.core.hasInferenceKey)
                    }
                }
                if let err = controller.core.keyError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 8, height: 8)
                        Text(controller.core.connectionText)
                            .foregroundStyle(controller.core.connection == .error ? .red : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .help(controller.core.connectionText)
                }

                LabeledContent("Model") {
                    HStack(spacing: 8) {
                        TextField(
                            "",
                            text: $modelDraft,
                            prompt: Text(
                                controller.config.apiProtocol == .anthropic
                                    ? "claude-sonnet-4-6"
                                    : "gpt-6-luna, qwen3-32b"
                            )
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { commitModelDraft() }
                        Menu("Models") {
                            ForEach(controller.core.modelIDs.sorted(), id: \.self) { id in
                                Button(id) {
                                    modelDraft = id
                                    controller.applyConfig { $0.modelID = id }
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .disabled(controller.core.modelIDs.isEmpty)
                        Button("Apply") { commitModelDraft() }
                            .disabled(modelDraft.trimmingCharacters(in: .whitespacesAndNewlines) == controller.config.modelID)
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

                if controller.config.apiProtocol == .openAICompatible {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("Thinking Parameter", selection: Binding(
                            get: { controller.config.thinkingParameterStyle },
                            set: { style in controller.applyConfig { $0.thinkingParameterStyle = style } }
                        )) {
                            ForEach(ThinkingParameterStyle.allCases, id: \.self) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                        Text("Controls whether chat_template_kwargs.enable_thinking is sent. Auto enables it for local/LAN servers and omits it for cloud APIs.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Uses native Anthropic Messages API with extended thinking and ephemeral prompt caching.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Picker("Visual Coordinates", selection: Binding(
                    get: { controller.config.coordinateSpace },
                    set: { c in controller.applyConfig { $0.coordinateSpace = c } }
                )) {
                    Text("norm1000 (0..1000 normalized)").tag(CoordinateSpace.norm1000)
                    Text("Raw Pixels").tag(CoordinateSpace.pixels)
                }
            }
            .disabled(!controller.isCoreConnected)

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
                    LabeledContent("STT Base URL") {
                        HStack(spacing: 8) {
                            TextField("", text: $sttURLDraft, prompt: Text(controller.config.sttBaseURL == nil ? "Required with Anthropic" : "Blank = reuse inference server"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { commitSTTServerURL() }
                            Button("Apply") { commitSTTServerURL() }
                        }
                    }
                    if let sttURLValidationError {
                        Text(sttURLValidationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    LabeledContent("STT API Key") {
                        HStack(spacing: 8) {
                            SecureField(
                                "",
                                text: $sttAPIKeyDraft,
                                prompt: Text(
                                    controller.hasSTTAPIKey
                                        ? "Saved for this server (type to replace)"
                                        : "Blank = reuse inference key on same server"
                                )
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { saveSTTAPIKey() }
                            Button("Save") { saveSTTAPIKey() }
                            .disabled(sttAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("Clear", role: .destructive) {
                                sttAPIKeyDraft = ""
                                controller.setSTTKey(nil)
                            }
                            .disabled(!controller.hasSTTAPIKey)
                        }
                    }
                    if let err = controller.sttKeyError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    LabeledContent("STT Model") {
                        TextField("", text: $sttModelDraft, prompt: Text("whisper-1"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: sttModelDraft) { _, next in
                                let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !clean.isEmpty { controller.applyConfig { $0.sttModelID = clean } }
                            }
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
            .disabled(!controller.isCoreConnected)
        }
        .formStyle(.grouped)
        .onAppear {
            urlDraft = controller.config.serverBaseURL.absoluteString
            modelDraft = controller.config.modelID
            sttURLDraft = controller.config.sttServerURL?.absoluteString ?? ""
            sttModelDraft = controller.config.sttModelID
        }
        .onChange(of: controller.config.modelID) { _, next in
            if modelDraft != next {
                modelDraft = next
            }
        }
        .onChange(of: controller.config.serverBaseURL) { _, next in
            let nextStr = next.absoluteString
            if urlDraft != nextStr {
                urlDraft = nextStr
            }
        }
    }
}

// MARK: - 2. Interaction & Voice Pane

private struct InteractionSettingsPane: View {
    let controller: AppController
    @State private var customPTTDraft = ""
    @State private var commandBarDraft = ""
    @State private var ttsURLDraft = ""
    @State private var ttsURLValidationError: String?
    @State private var ttsAPIKeyDraft = ""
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

                    if controller.config.ttsBackend == .paradee {
                        HStack {
                            Picker("Voice", selection: Binding(
                                get: { controller.config.ttsParadeeVoice },
                                set: { v in controller.applyConfig { $0.ttsParadeeVoice = v } }
                            )) {
                                ForEach(ParadeeEngine.voices) { v in
                                    Text(v.name).tag(v.id)
                                }
                            }
                            Button("Test") {
                                controller.testTTSVoice()
                            }
                        }
                        if let status = controller.core.voiceStatus {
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
                        LabeledContent("TTS Base URL") {
                            HStack(spacing: 8) {
                                TextField("", text: $ttsURLDraft, prompt: Text(controller.config.ttsBaseURL == nil ? "Required with Anthropic" : "Blank = reuse inference server"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commitTTSServerURL() }
                                Button("Apply") { commitTTSServerURL() }
                                Button("Test") { controller.testTTSVoice() }
                            }
                        }
                        if let ttsURLValidationError {
                            Text(ttsURLValidationError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        LabeledContent("TTS API Key") {
                            HStack(spacing: 8) {
                                SecureField(
                                    "",
                                    text: $ttsAPIKeyDraft,
                                    prompt: Text(
                                        controller.core.hasSpeechKey
                                            ? "Saved for this server (type to replace)"
                                            : "Blank = reuse inference key on same server"
                                    )
                                )
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { saveTTSAPIKey() }
                                Button("Save") { saveTTSAPIKey() }
                                .disabled(ttsAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                Button("Clear", role: .destructive) {
                                    ttsAPIKeyDraft = ""
                                    Task { await controller.setKey(.speech, nil) }
                                }
                                .disabled(!controller.core.hasSpeechKey)
                            }
                        }
                        if let err = controller.core.keyError {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        LabeledContent("Model & Voice") {
                            HStack(spacing: 8) {
                                TextField("", text: $ttsModelDraft, prompt: Text("kokoro"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: ttsModelDraft) { _, next in
                                        let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !clean.isEmpty { controller.applyConfig { $0.ttsServerModel = clean } }
                                    }
                                TextField("", text: $ttsVoiceDraft, prompt: Text("af_heart"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: ttsVoiceDraft) { _, next in
                                        let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !clean.isEmpty { controller.applyConfig { $0.ttsServerVoice = clean } }
                                    }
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
            .disabled(!controller.isCoreConnected)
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

    @discardableResult
    private func commitTTSServerURL() -> Bool {
        let trimmed = ttsURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmed)
        guard trimmed.isEmpty || url.flatMap(APIEndpointAuth.origin) != nil else {
            ttsURLValidationError = "Enter a valid http:// or https:// URL, or leave blank to reuse the inference server"
            return false
        }
        ttsURLValidationError = nil
        controller.applyConfig { $0.ttsServerURL = trimmed.isEmpty ? nil : url }
        return true
    }

    /// Applies the URL first, so the key is saved for the server on screen.
    private func saveTTSAPIKey() {
        let clean = ttsAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, commitTTSServerURL() else { return }
        Task {
            if await controller.setKey(.speech, clean) { ttsAPIKeyDraft = "" }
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
                    subtitle: controller.usesRemoteCore
                        ? "Required for ⌃ Control Push-to-Talk and hotkeys."
                        : "Required for ⌃ Control Push-to-Talk, hotkeys, and reading/clicking UI controls.",
                    granted: controller.accessibilityGranted && (controller.usesRemoteCore || controller.core.hasAccessibility),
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

                if !controller.usesRemoteCore {
                    permissionRow(
                        title: "Screen Recording",
                        subtitle: "Used on demand for visual queries, canvas/image apps, and screenshots.",
                        granted: controller.core.hasScreenRecording,
                        requestTitle: "Register & Prompt",
                        onRequest: {
                            controller.askForScreenRecording()
                        },
                        onOpenSettings: {
                            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                        }
                    )
                }

                LabeledContent("Global Hotkey Tap (⌃ Control)") {
                    Text(controller.hotkeysActive ? "Active" : (controller.hotkeysError ?? "Waiting for Accessibility…"))
                        .foregroundStyle(controller.hotkeysActive ? .green : .orange)
                }

                Text("Permission status updates automatically every 1.5 s while this pane is open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if controller.usesRemoteCore {
                Section("Permissions on \(controller.coreName)") {
                    if controller.isCoreConnected {
                        remotePermission("Accessibility", granted: controller.core.hasAccessibility)
                        remotePermission("Screen Recording", granted: controller.core.hasScreenRecording)
                        if !controller.core.hasAccessibility || !controller.core.hasScreenRecording {
                            Text("Grant these on \(controller.coreName) itself: open Clients & Permissions from ctrl core's menu there.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text(controller.core.connectionText).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Takeover & Safety Policy") {
                Text("Excluded Apps, password fields, system lock/logout chords, and URL secret leaks are blocked silently. " + takeover)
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
            .disabled(!controller.isCoreConnected)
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

    private var takeover: String {
        controller.usesRemoteCore
            ? "Clicking, scrolling or typing on \(controller.coreName) interrupts ctrl immediately. What you do on this Mac does not, except pressing Esc twice."
            : "Clicking, scrolling, typing, or pressing Esc twice interrupts ctrl immediately. Moving the mouse does not."
    }

    private func remotePermission(_ title: String, granted: Bool) -> some View {
        LabeledContent {
            Text(granted ? "Granted" : "Missing").foregroundStyle(granted ? Color.secondary : .orange)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(granted ? .green : .orange)
            }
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
    @FocusState private var editingProfile: Bool
    @State private var newHotword = ""
    @State private var historyQuery = ""

    var body: some View {
        Form {
            Section("User Profile (Cached Zone 1 — Stored in SQLite)") {
                TextEditor(text: $profileDraft)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 80)
                    .focused($editingProfile)
                    .onChange(of: profileDraft) { _, next in
                        if next != controller.profileText { controller.saveProfile(next) }
                    }
                    .onChange(of: controller.profileText) { _, next in
                        if !editingProfile { profileDraft = next }
                    }
                HStack {
                    Text("Live-saved to SQLite. Start a New Thread to refresh cached Zone 1.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Apply to New Thread") {
                        Task { await controller.startNewThread() }
                    }
                    .controlSize(.small)
                }
            }

            if !controller.skills.pending.isEmpty {
                Section("Pending Skill Approvals (\(controller.skills.pending.count))") {
                    Text("Drafted after reading screen/app content — review before activating (or say \"save it\" / \"discard\" hands-free).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(controller.skills.pending, id: \.document.metadata.name) { pending in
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
                                controller.open(.skill(name: meta.name, pending: true))
                            } label: {
                                Image(systemName: "doc.text")
                            }
                            .buttonStyle(.plain)
                            .help("Inspect pending markdown draft")
                            Button("Approve") {
                                controller.edit(.approveSkill(meta.name))
                            }
                            .controlSize(.small)
                            Button("Discard", role: .destructive) {
                                controller.edit(.rejectSkill(meta.name))
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Skills (~/.ctrl/skills/ — \(controller.skills.active.count) indexed)") {
                HStack {
                    Text("Preference skills load directly into Zone 1; app & workflow skills load on demand. Start a New Thread to refresh cached Zone 1 after editing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { controller.edit(.reloadSkills) }
                        .controlSize(.small)
                    Button("Open Folder") { controller.open(.skillsFolder) }
                        .controlSize(.small)
                    Button("Apply to New Thread") {
                        Task { await controller.startNewThread() }
                    }
                    .controlSize(.small)
                }

                if !controller.skills.diagnostics.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.skills.diagnostics, id: \.self) { diag in
                            Label(diag, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                if controller.skills.active.isEmpty {
                    Text("No skills found yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(controller.skills.active, id: \.name) { skill in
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
                            controller.open(.skill(name: skill.name, pending: false))
                        } label: {
                            Image(systemName: "doc.text")
                        }
                        .buttonStyle(.plain)
                        .help("Open markdown file")
                        Button(role: .destructive) {
                            controller.edit(.deleteSkill(skill.name))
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
                        Button("Retry Migration") { controller.edit(.retryRuleMigration) }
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
                                controller.edit(.deleteRule(rule.id))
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
                        controller.edit(.addHotword(newHotword, pinned: true))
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
                            controller.edit(.pinHotword(hw.term, pinned: !hw.pinned))
                        } label: {
                            Image(systemName: hw.pinned ? "pin.fill" : "pin")
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            controller.edit(.deleteHotword(hw.term))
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
                        .onChange(of: historyQuery) { _, q in controller.edit(.searchHistory(q)) }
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
                Text(controller.inventoryText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .disabled(!controller.isCoreConnected)
        .onAppear {
            profileDraft = controller.profileText
            controller.edit(.reload)
        }
    }
}
