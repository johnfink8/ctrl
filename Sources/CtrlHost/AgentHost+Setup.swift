import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlLink
import Foundation

extension AgentHost {
    // MARK: - Settings

    func changeSettings(_ settings: HostSettings) {
        let old = config
        guard settings != old else { return }
        config = settings
        saveSettings()
        if old.startsAtLogin != config.startsAtLogin { applyStartAtLogin() }

        let addressChanged = old.apiProtocol != config.apiProtocol || old.serverBaseURL != config.serverBaseURL
        if addressChanged || old.ttsServerURL != config.ttsServerURL { refreshSavedKeys() }

        if addressChanged || old.thinkingParameterStyle != config.thinkingParameterStyle {
            if addressChanged { forgetModels() }
            reconnect()
        } else if let coordinator {
            let latest = config
            let modelChanged = old.modelID != config.modelID
            Task {
                await coordinator.updateConfig(latest)
                if modelChanged { await checkServer() }
            }
        }

        if !config.ttsEnabled || old.ttsBackend != config.ttsBackend { speech.stop() }
        speech.prepare(for: config)
    }

    private func forgetModels() {
        state.modelIDs = []
        state.contextWindow = nil
    }

    private func saveSettings() {
        do {
            try services.saveSettings(config)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
        }
    }

    func applyStartAtLogin() {
        guard let startAtLogin = services.startAtLogin else { return }
        state.loginItemProblem = startAtLogin(config.startsAtLogin)
        if let problem = state.loginItemProblem {
            CtrlLogger.shared.warn("app", "Start at login should be \(config.startsAtLogin ? "on" : "off"): \(problem)")
        } else {
            CtrlLogger.shared.info("app", "Start at login is \(config.startsAtLogin ? "on" : "off")")
        }
    }

    func refreshPermissions() {
        let granted = services.permissions()
        state.hasAccessibility = granted.accessibility
        state.hasScreenRecording = granted.screenRecording
    }

    // MARK: - API Keys

    private func slot(for key: HostKey) -> (key: SecretKey, server: URL?) {
        switch key {
        case .inference: return (.inferenceAPIKey, config.serverBaseURL)
        case .speech: return (.ttsAPIKey, config.ttsBaseURL)
        }
    }

    private func hasSavedKey(_ key: HostKey) -> Bool {
        let slot = slot(for: key)
        guard let server = slot.server else { return false }
        return savedKey { try $0.read(slot.key, for: server) } != nil
    }

    /// Reads a saved key, showing a Keychain failure in Settings.
    func savedKey(_ read: (any SecretStore) throws -> String?) -> String? {
        do {
            return try read(services.secretStore)
        } catch {
            state.keyError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to read API key: \(error)")
            return nil
        }
    }

    /// Updates which keys Settings shows as saved for the servers now selected.
    func refreshSavedKeys() {
        state.keyError = nil
        state.hasInferenceKey = hasSavedKey(.inference)
        state.hasSpeechKey = hasSavedKey(.speech)
    }

    /// Saves or clears a key for the server it is currently used with.
    func setKey(_ key: HostKey, value: String?) -> Bool {
        let slot = slot(for: key)
        guard let server = slot.server else {
            state.keyError = HostSettings.missingSpeechServer
            return false
        }
        guard writeKey(value, slot.key, for: server) else { return false }
        refreshSavedKeys()
        if key == .inference { reconnect() }
        return true
    }

    private func writeKey(_ value: String?, _ key: SecretKey, for server: URL) -> Bool {
        do {
            try services.secretStore.write(value, key, for: server)
            return true
        } catch {
            state.keyError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to write \(key.rawValue) to Keychain: \(error)")
            return false
        }
    }

    // MARK: - Model Server

    func makeModel() -> any InferenceClient & InferenceBackend {
        services.makeModel(config, savedKey { try $0.read(.inferenceAPIKey, for: config.serverBaseURL) })
    }

    /// Has the agent use the current server, protocol and key from now on, then checks the server. A task that is running
    /// carries on there.
    private func reconnect() {
        guard let coordinator else {
            makeCoordinator()
            Task { await checkServer() }
            return
        }
        let model = makeModel()
        let latest = config
        Task {
            await coordinator.use(model, config: latest)
            await checkServer()
        }
    }

    /// Applies the Base URL, model ID and an optional new API key for that URL together, then checks the server once.
    func connect(to url: URL, modelID: String, newKey: String?) -> Bool {
        if let newKey, !writeKey(newKey, .inferenceAPIKey, for: url) { return false }

        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlChanged = url != config.serverBaseURL
        let modelChanged = model != config.modelID
        if urlChanged { config.connect(to: url) }
        config.modelID = model
        if urlChanged || modelChanged {
            saveSettings()
            send(.settings(config))
        }
        refreshSavedKeys()

        if urlChanged || newKey != nil {
            if urlChanged { forgetModels() }
            reconnect()
        } else {
            let latest = config
            Task {
                if modelChanged { await coordinator?.updateConfig(latest) }
                await checkServer()
            }
        }
        return true
    }

    private var trimmedModelID: String { config.modelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func beginServerCheck(_ status: String) -> UInt64 {
        serverCheck &+= 1
        state.isCheckingServer = false
        report(.connecting, status)
        return serverCheck
    }

    private func report(_ connection: ServerConnectionState, _ text: String) {
        state.connection = connection
        state.connectionText = text
    }

    func noteConversationSize() async {
        guard let tokens = await coordinator?.conversationTokens else { return }
        state.conversationTokens = tokens
    }

    /// Lists the server's models, picks one if none is chosen, and has it read the conversation.
    func checkServer() async {
        let server = config.serverBaseURL
        let check = beginServerCheck("Probing \(server.host() ?? "server")…")
        state.isCheckingServer = true
        defer { if check == serverCheck { state.isCheckingServer = false } }
        let client = makeModel()
        do {
            let models: [ModelInfo]
            do {
                models = try await client.listModels(timeoutSeconds: 6)
            } catch InferenceError.httpStatus(let code, _) where (code == 404 || code == 405) && !trimmedModelID.isEmpty {
                // Some OpenAI-compatible gateways omit `/models`, so let the warm-up below test the configured model.
                models = []
            }
            if server == config.serverBaseURL { state.modelIDs = models.map(\.id) }
            guard check == serverCheck else { return }

            if trimmedModelID.isEmpty {
                guard let only = models.first(where: { $0.status == "loaded" }) ?? (models.count == 1 ? models[0] : nil) else {
                    report(.warning, models.isEmpty ? "Connected — enter a model ID" : "Connected — choose from Models (\(models.count))")
                    return
                }
                config.modelID = only.id
                saveSettings()
                send(.settings(config))
                await coordinator?.updateConfig(config)
                guard check == serverCheck else { return }
            } else if !models.isEmpty, !models.contains(where: { $0.id == trimmedModelID }) {
                // Never silently swap the user's configured model.
                let some = models.map(\.id).prefix(3).joined(separator: ", ")
                CtrlLogger.shared.warn("app", "Model '\(trimmedModelID)' is not in the server's list (which starts: \(some))")
                // Cloud providers accept names they do not list, such as aliases, so there the warm-up decides.
                guard !APIEndpointAuth.isLocalOrLANHost(server) else {
                    report(.warning, "Model '\(trimmedModelID)' not found — select from Models (\(models.count))")
                    return
                }
            }

            guard let coordinator else {
                report(.error, agentInitError ?? "Agent not initialized")
                return
            }
            let model = config.modelID
            state.contextWindow = models.first { $0.id == model }?.nCtx
            await coordinator.setContextWindow(state.contextWindow)
            let warm = try await coordinator.warmUpThread()
            await noteConversationSize()
            guard check == serverCheck else { return }
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ready"
            report(.ready, "\(model) • Ready (warmed \(ttft))")
            CtrlLogger.shared.info("app", "Connected to \(server.absoluteString): \(model) warmed in \(ttft)")
        } catch is ModelReplaced {
            // Whatever replaced it has the new one checked.
            return
        } catch is CancellationError {
            // Esc Esc ends the wait for a running task as well.
            guard check == serverCheck, !isShuttingDown else { return }
            await checkServer()
        } catch {
            guard check == serverCheck else { return }
            CtrlLogger.shared.warn("app", "Server check failed at \(server.absoluteString): \(error)")
            let message = Self.conciseServerError(error)
            if case InferenceError.httpStatus(let code, _) = error, code == 401 || code == 403 {
                report(.error, state.hasInferenceKey
                    ? "Authentication failed (HTTP \(code)) — check API key"
                    : "No API key saved for \(server.host() ?? "this server") (HTTP \(code))")
            } else if APIEndpointAuth.isLocalOrLANHost(server),
                message.localizedCaseInsensitiveContains("offline") || message.localizedCaseInsensitiveContains("not permitted") {
                report(.error, "Local Network blocked or offline (check System Settings > Privacy & Security > Local Network)")
            } else {
                report(.error, message)
            }
        }
    }

    /// Extracts a concise, human-readable error message from HTTP JSON error payloads (Anthropic/OpenAI).
    private static func conciseServerError(_ error: Error) -> String {
        guard case InferenceError.httpStatus(let code, let body) = error else { return "\(error)" }
        if let data = body.data(using: .utf8),
           let root = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue {
            let messages = [root["error"]?.objectValue?["message"]?.stringValue, root["message"]?.stringValue]
            if let message = messages.compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                return "HTTP \(code): \(message)"
            }
        }
        return "HTTP \(code): \(body.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}
