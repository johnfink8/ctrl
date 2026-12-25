import AppKit
import AVFoundation
import CtrlAudio
import CtrlCore
import CtrlLink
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
    @State private var limitDraft: String = ""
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
        if clean != controller.coreSettings?.modelID {
            controller.changeCoreSettings { $0.modelID = clean }
        }
    }

    /// The limit as typed, with or without separators. Nil if it is not a number of tokens, `.some(nil)` if there is none.
    private var typedLimit: Int?? {
        let digits = limitDraft.filter { !$0.isWhitespace && !",.'".contains($0) }
        if digits.isEmpty { return .some(nil) }
        guard let limit = Int(digits), limit > 0 else { return nil }
        return .some(limit)
    }

    private func commitLimitDraft() {
        guard let limit = typedLimit else { return }
        if limit != controller.coreSettings?.contextLimit { controller.changeCoreSettings { $0.contextLimit = limit } }
        limitDraft = limit?.formatted() ?? ""
    }

    private func limitNote(_ core: HostSettings) -> String {
        guard typedLimit != nil else { return "Enter a number of tokens, or leave it empty to use all the model can read." }
        var note = "ctrl shortens the oldest part of its conversation before it gets this long."
        if let window = controller.core.contextWindow, let limit = core.contextLimit, limit > window {
            note += " This model can only read \(window.formatted()), so that is the limit."
        }
        if controller.core.conversationTokens > 0 { note += " It is about \(controller.core.conversationTokens.formatted()) tokens long now." }
        return note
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

            if let core = controller.coreSettings {
                Section("Inference API") {
                    Picker("Protocol", selection: Binding(
                        get: { core.apiProtocol },
                        set: { proto in controller.changeCoreSettings { $0.apiProtocol = proto } }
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
                                    core.apiProtocol == .anthropic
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
                                        controller.changeCoreSettings { $0.modelID = id }
                                    }
                                }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .disabled(controller.core.modelIDs.isEmpty)
                            Button("Apply") { commitModelDraft() }
                                .disabled(modelDraft.trimmingCharacters(in: .whitespacesAndNewlines) == core.modelID)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Context Limit") {
                            HStack(spacing: 8) {
                                TextField("", text: $limitDraft, prompt: Text(controller.core.contextWindow?.formatted() ?? "All the model can read"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commitLimitDraft() }
                                Text("tokens")
                                    .foregroundStyle(.secondary)
                                Button("Apply") { commitLimitDraft() }
                                    .disabled(typedLimit == nil || typedLimit == .some(core.contextLimit))
                            }
                        }
                        Text(limitNote(core))
                            .font(.caption)
                            .foregroundStyle(typedLimit == nil ? .red : .secondary)
                    }

                    Picker("Thinking Mode", selection: Binding(
                        get: { core.thinkingMode },
                        set: { m in controller.changeCoreSettings { $0.thinkingMode = m } }
                    )) {
                        Text("Always On (Recommended)").tag(ThinkingMode.on)
                        Text("Escalate on complex / stuck").tag(ThinkingMode.escalate)
                        Text("Off (Fastest)").tag(ThinkingMode.off)
                    }

                    if core.apiProtocol == .openAICompatible {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Thinking Parameter", selection: Binding(
                                get: { core.thinkingParameterStyle },
                                set: { style in controller.changeCoreSettings { $0.thinkingParameterStyle = style } }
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
                        get: { core.coordinateSpace },
                        set: { c in controller.changeCoreSettings { $0.coordinateSpace = c } }
                    )) {
                        Text("norm1000 (0..1000 normalized)").tag(CoordinateSpace.norm1000)
                        Text("Raw Pixels").tag(CoordinateSpace.pixels)
                    }
                }
                .disabled(!controller.isCoreConnected)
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
                    LabeledContent("STT Base URL") {
                        HStack(spacing: 8) {
                            TextField("", text: $sttURLDraft, prompt: Text(controller.sttBaseURL == nil ? "Required" : "Blank = reuse inference server"))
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
        }
        .formStyle(.grouped)
        .onAppear {
            sttURLDraft = controller.config.sttServerURL?.absoluteString ?? ""
            sttModelDraft = controller.config.sttModelID
        }
        .onChange(of: controller.coreSettings?.modelID, initial: true) { _, next in modelDraft = next ?? "" }
        .onChange(of: controller.coreSettings?.contextLimit, initial: true) { _, next in limitDraft = next?.formatted() ?? "" }
        .onChange(of: controller.coreSettings?.serverBaseURL, initial: true) { _, next in urlDraft = next?.absoluteString ?? "" }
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
                if let problem = shortcutError ?? controller.hotkeysError {
                    Text(problem)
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

            if let core = controller.coreSettings {
                Section("Spoken Output (Text-to-Speech)") {
                    Toggle("Speak Replies Aloud", isOn: Binding(
                        get: { core.ttsEnabled },
                        set: { on in controller.changeCoreSettings { $0.ttsEnabled = on } }
                    ))

                    if core.ttsEnabled {
                        Picker("TTS Engine", selection: Binding(
                            get: { core.ttsBackend },
                            set: { b in controller.changeCoreSettings { $0.ttsBackend = b } }
                        )) {
                            ForEach(TTSBackendChoice.allCases, id: \.self) { choice in
                                Text(choice.displayName).tag(choice)
                            }
                        }

                        if core.ttsBackend == .paradee {
                            HStack {
                                Picker("Voice", selection: Binding(
                                    get: { core.ttsParadeeVoice },
                                    set: { v in controller.changeCoreSettings { $0.ttsParadeeVoice = v } }
                                )) {
                                    ForEach(BuiltInVoice.allCases) { v in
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
                        } else if core.ttsBackend == .appleSystem {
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
                                    TextField("", text: $ttsURLDraft, prompt: Text(core.ttsBaseURL == nil ? "Required with Anthropic" : "Blank = reuse inference server"))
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
                                            if !clean.isEmpty { controller.changeCoreSettings { $0.ttsServerModel = clean } }
                                        }
                                    TextField("", text: $ttsVoiceDraft, prompt: Text("af_heart"))
                                        .labelsHidden()
                                        .textFieldStyle(.roundedBorder)
                                        .onChange(of: ttsVoiceDraft) { _, next in
                                            let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                            if !clean.isEmpty { controller.changeCoreSettings { $0.ttsServerVoice = clean } }
                                        }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Speaking Rate")
                                Spacer()
                                Text(String(format: "%.2f×", core.ttsRate))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { core.ttsRate },
                                    set: { v in controller.changeCoreSettings { $0.ttsRate = v } }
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
        }
        .formStyle(.grouped)
        .onAppear {
            commandBarDraft = controller.config.commandBarShortcut
            if case .customCombo(let c) = controller.config.pushToTalkTrigger {
                customPTTDraft = c
            }
        }
        .onChange(of: controller.coreSettings?.ttsServerURL, initial: true) { _, next in ttsURLDraft = next?.absoluteString ?? "" }
        // These two are saved while typing, so what comes back must not replace what is being typed.
        .onChange(of: controller.coreSettings?.ttsServerModel, initial: true) { _, next in
            if let next, ttsModelDraft.trimmingCharacters(in: .whitespacesAndNewlines) != next { ttsModelDraft = next }
        }
        .onChange(of: controller.coreSettings?.ttsServerVoice, initial: true) { _, next in
            if let next, ttsVoiceDraft.trimmingCharacters(in: .whitespacesAndNewlines) != next { ttsVoiceDraft = next }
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
        controller.changeCoreSettings { $0.ttsServerURL = trimmed.isEmpty ? nil : url }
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
            Section("Permissions on This Mac") {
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

                LabeledContent("Shortcuts") {
                    Text(controller.hotkeysError ?? "Working")
                        .foregroundStyle(controller.hotkeysError == nil ? .green : .orange)
                }

                Text("ctrl needs no Accessibility permission here. It sees only which modifier keys are down, how many keys were pressed, and Esc while there is something to stop.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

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

            Section("Takeover & Safety Policy") {
                Text("Excluded Apps, password fields, system lock/logout chords, and URL secret leaks are blocked silently. " + takeover)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let core = controller.coreSettings {
                Section("Excluded Apps (Never Read or Controlled)") {
                    ForEach(core.excludedBundleIDs, id: \.self) { bid in
                        HStack {
                            Text(bid).font(.system(.body, design: .monospaced))
                            Spacer()
                            Button(role: .destructive) {
                                controller.changeCoreSettings { $0.excludedBundleIDs.removeAll { $0 == bid } }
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
                            controller.changeCoreSettings {
                                if !$0.excludedBundleIDs.contains(clean) { $0.excludedBundleIDs.append(clean) }
                            }
                            newExcludedBundle = ""
                        }
                    }
                }
                .disabled(!controller.isCoreConnected)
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

    private var takeover: String {
        "Clicking, scrolling or typing on \(controller.coreName) interrupts ctrl immediately. What you do on this Mac does not, except pressing Esc twice."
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
    @State private var journalQuery = ""

    var body: some View {
        Form {
            Section("User Profile") {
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
                Text("Saved as you type. ctrl reads changes with your next request.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                    Text("ctrl always knows your preferences, and reads app and workflow skills when it needs them. It notices edits with your next request.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { controller.edit(.reloadSkills) }
                        .controlSize(.small)
                    Button("Open Folder") { controller.open(.skillsFolder) }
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

            Section("Journal") {
                TextField("Search ctrl's journal…", text: $journalQuery)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: journalQuery) { _, query in controller.edit(.searchJournal(query)) }
                if controller.journal.isEmpty {
                    Text(journalQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "ctrl writes here what it did, once you have been away for a few minutes."
                        : "No matches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(controller.journal) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.text)
                            .textSelection(.enabled)
                        Text(Date(timeIntervalSince1970: entry.endedAt), format: .dateTime.month().day().hour().minute())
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
