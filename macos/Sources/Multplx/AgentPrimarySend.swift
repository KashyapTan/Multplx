import Foundation

struct AgentPrimaryBinding: Equatable {
    let provider: ChatHarness
    let session: String
    let generation: String
    let supportsSend: Bool
}

struct AgentConsoleDestination: Equatable {
    let connection: UUID
    let provider: ChatHarness
    let binding: AgentPrimaryBinding?
}

extension AgentPrimaryBinding {
    func requiresConsole(text: String, files: [ChatAttachment]) -> Bool {
        if !supportsSend { return true }
        if provider == .pi || (text.isEmpty && files.isEmpty) { return false }
        return !files.isEmpty || text.utf8.count > 512 || text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            || ActivityText.clean(text) != text || ChatTranscript.isOperational(text)
    }

    /// A verified terminal submission still needs an exact, new user row from the
    /// same native session. Never retry or insert a second copy after a possible write.
    func submitTerminal(_ text: String, home: URL, environment: [String: String]) async throws -> Bool {
        let root = try ChatRuntime.canonicalSlashHome(home)
        guard provider == .claude || provider == .cursor, supportsSend, !text.isEmpty,
              !SlashInvocation.isCommand(text), !requiresConsole(text: text, files: []),
              let source = ProviderActivitySource.hook(provider, home: root),
              source.session == session, source.generation == generation else {
            throw ChatFailure.unavailable("The selected console changed. Reopen its conversation.")
        }
        var prior = source.read(previous: nil)
        if prior == nil && FileManager.default.fileExists(atPath: source.url.path) {
            throw ChatFailure.unavailable("Wait for the provider transcript to reconnect.")
        }
        let existing = Set(prior?.messages.filter { $0.role == .user }.map(\.id) ?? [])
        var env = environment
        for key in ["MX_TASK_ID", "MX_REPORT_STATE_OVERRIDE", "MX_STATE_OVERRIDE", "TMUX", "TMUX_PANE"] {
            env.removeValue(forKey: key)
        }
        env["MX_HOME"] = root.path
        let payload = try JSONEncoder().encode(["provider": provider.rawValue, "session_id": session,
                                                "generation": generation, "text": text])
        let uncertain = ChatFailure.managedDeliveryUnconfirmed(
            "\(provider.displayName) did not confirm this message. Check its conversation and composer before retrying.")
        try Task.checkCancellation()
        let data: Data
        do {
            data = try await ChatRuntime.command(
                PortfolioRuntime.defaultExecutable(environment: env),
                ["send", "--workspace-primary", root.path], environment: env, input: payload,
                timeout: 18, submitsMessage: true)
        } catch let failure as ChatFailure {
            if failure.isDeliveryUnconfirmed { throw uncertain }
            if failure.localizedDescription.contains("target '--workspace-primary'") { return false }
            throw failure
        }
        guard let receipt = try? JSONDecoder().decode([String: String].self, from: data),
              receipt["schema"] == "mx-workspace-primary-send.v1", receipt["provider"] == provider.rawValue,
              receipt["session_id"] == session, receipt["generation"] == generation else { throw uncertain }
        if receipt["status"] == "manual" { return false }
        guard receipt["status"] == "submitted" else { throw uncertain }
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            guard !Task.isCancelled, ProviderActivitySource.hook(provider, home: root) == source else { throw uncertain }
            if let snapshot = source.read(previous: prior) {
                prior = snapshot
                if snapshot.messages.contains(where: { $0.role == .user && $0.text == text && !existing.contains($0.id) }),
                   ProviderActivitySource.hook(provider, home: root) == source { return true }
            }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { throw uncertain }
        } while ContinuousClock.now < deadline
        throw uncertain
    }
}
