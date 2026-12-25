import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlLink
import Foundation

extension AgentHost {
    // MARK: - Settings

    func changeSettings(_ settings: HostSettings) {
        let old = config
        guard settings != old.host else { return }
        config.host = settings
        saveSettings()

        let addressChanged = old.apiProtocol != config.apiProtocol || old.serverBaseURL != config.serverBaseURL
        if addressChanged || old.ttsServerURL != config.ttsServerURL { refreshSavedKeys() }

        if addressChanged || old.thinkingParameterStyle != config.thinkingParameterStyle {
            if addressChanged { state.modelIDs = [] }
            reconnect(reason: "server connection changed")
        } else if let coordinator {
            let needsNewThread = old.modelID != config.modelID || old.ttsEnabled != config.ttsEnabled
            let latest = config
            Task {
                await coordinator.updateConfig(latest)
                if needsNewThread { await startNewThread() }
            }
        }

        if !config.ttsEnabled || old.ttsBackend != config.ttsBackend { speech.stop() }
        speech.prepare(for: config)
    }

    private func saveSettings() {
        do {
            try services.saveSettings(config.host)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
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
            state.keyError = CtrlConfig.missingSpeechServer
            return false
        }
        guard writeKey(value, slot.key, for: server) else { return false }
        refreshSavedKeys()
        if key == .inference { reconnect(reason: "API key changed") }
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

    /// Replaces the agent so its next request uses the current server, protocol and key, then checks the server.
    private func reconnect(reason: String) {
        let previous = coordinator
        rebuildCoordinator()
        Task {
            await previous?.cancelAllTurns(reason: reason)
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
            send(.settings(config.host))
        }
        refreshSavedKeys()

        if urlChanged || newKey != nil {
            if urlChanged { state.modelIDs = [] }
            reconnect(reason: "server connection changed")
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

    /// Lists the server's models, picks one if none is chosen, and warms up the thread.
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
                send(.settings(config.host))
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
            await coordinator.setContextWindow(models.first { $0.id == model }?.nCtx)
            let warm = try await coordinator.warmUpThread()
            guard check == serverCheck else { return }
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ready"
            report(.ready, "\(model) • Ready (warmed \(ttft))")
            CtrlLogger.shared.info("app", "Connected to \(server.absoluteString): \(model) warmed in \(ttft)")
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

    func startNewThread() async {
        cancelIdleCompaction()
        waiting.removeAll()
        guard let coordinator else { return }
        let check = beginServerCheck("Warming up \(config.modelID)…")
        do {
            try await coordinator.resetThread()
            reloadMemory()
            let warm = try await coordinator.warmUpThread()
            guard check == serverCheck else { return }
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ok"
            report(.ready, "\(config.modelID) • New thread (\(ttft))")
            send(.clearStatus)
        } catch {
            guard check == serverCheck else { return }
            report(.error, "Reset failed: \(Self.conciseServerError(error))")
            CtrlLogger.shared.warn("app", "Thread reset/warmup failed: \(error)")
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
