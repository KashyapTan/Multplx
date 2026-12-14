import Foundation

enum ProviderStatus: Equatable {
    case checking, missing, signedOut, connected, unknown
}

/// A CLI's current credential report and model choices. No secrets, raw command
/// output or account identifiers cross into the settings state.
struct ProviderAccount {
    let status: ProviderStatus
    var models: [String] = []
    var detail: String?

    static func inspect(_ provider: ChatHarness, environment: [String: String]) async -> Self {
        guard let executable = ChatRuntime.harnessExecutable(provider, environment: environment) else {
            return Self(status: .missing)
        }
        func read(_ arguments: [String]) async throws -> WorkspaceCommandResult {
            try await WorkspaceCommand.run(executable, arguments, environment: environment,
                                           timeout: .seconds(8), timeoutMessage: "Account check timed out.")
        }
        do {
            switch provider {
            case .codex:
                let result = try await read(["login", "status"])
                let lines = (result.diagnostic + "\n" + String(decoding: result.output, as: UTF8.self))
                    .split(whereSeparator: \.isNewline)
                if result.status == 1, lines.contains("Not logged in") { return Self(status: .signedOut) }
                guard result.status == 0, lines.contains(where: { $0.hasPrefix("Logged in") }) else { return unknown }
                let catalog = try? await read(["debug", "models", "--bundled"])
                return Self(status: .connected, models: codexModels(catalog))

            case .claude:
                let result = try await read(["auth", "status", "--json"])
                let account = try JSONDecoder().decode(ClaudeStatus.self, from: result.output)
                if !account.loggedIn, [0, 1].contains(result.status) { return Self(status: .signedOut) }
                guard account.loggedIn, result.status == 0 else { return unknown }
                if let expiry = account.loginExpiresAt,
                   let date = (try? Date(expiry, strategy: .iso8601)) ??
                      (try? Date(expiry, strategy: .iso8601.time(includingFractionalSeconds: true))),
                   date <= Date() {
                    return Self(status: .signedOut, detail: "Your Claude sign-in expired.")
                }
                return Self(status: .connected, models: ["sonnet", "opus", "haiku", "fable"])

            case .cursor:
                let result = try await read(["status", "--format", "json"])
                let account = try JSONDecoder().decode(CursorStatus.self, from: result.output)
                if !account.isAuthenticated, ["partially-authenticated", "unauthenticated"].contains(account.status) {
                    return Self(status: .signedOut)
                }
                guard result.status == 0, account.isAuthenticated, account.status == "authenticated" else { return unknown }
                let catalog = try? await read(["models"])
                return Self(status: .connected, models: cursorModels(catalog))

            case .pi:
                // Pi's list is already filtered by configured credentials across
                // providers. Suppress extensions and never request credential output.
                let result = try await read(["--list-models", "--no-extensions"])
                guard result.status == 0 else { return unknown }
                let text = String(decoding: result.output, as: UTF8.self)
                if text.hasPrefix("No models available.") { return Self(status: .signedOut) }
                let rows = text.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
                guard let start = rows.firstIndex(where: { $0.starts(with: ["provider", "model", "context"]) }) else {
                    return unknown
                }
                let models = rows.dropFirst(start + 1).compactMap { fields -> String? in
                    guard fields.count >= 6, ["yes", "no"].contains(fields[4]) else { return nil }
                    return "\(fields[0])/\(fields[1])"
                }
                let options = choices(models)
                return options.isEmpty ? unknown : Self(status: .connected, models: options)
            }
        } catch {
            return unknown
        }
    }

    private static let unknown = Self(status: .unknown, detail: "Couldn’t verify this CLI. Update it or check again.")
    private struct ClaudeStatus: Decodable {
        let loggedIn: Bool
        let loginExpiresAt: String?
    }

    private struct CursorStatus: Decodable {
        let isAuthenticated: Bool
        let status: String
    }

    private struct CodexCatalog: Decodable {
        let models: [Model]
        struct Model: Decodable {
            let slug: String
            let visibility: String
        }
    }

    private static func codexModels(_ result: WorkspaceCommandResult?) -> [String] {
        guard let result, result.status == 0,
              let catalog = try? JSONDecoder().decode(CodexCatalog.self, from: result.output) else { return [] }
        return choices(catalog.models.filter { $0.visibility == "list" }.map(\.slug))
    }

    private static func cursorModels(_ result: WorkspaceCommandResult?) -> [String] {
        guard let result, result.status == 0 else { return [] }
        let lines = String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(of: "Available models") else { return [] }
        return choices(lines.dropFirst(header + 1).compactMap { line in
            guard let separator = line.range(of: " - ") else { return nil }
            return String(line[..<separator.lowerBound])
        })
    }

    private static func choices(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { id in
            !id.isEmpty && id.utf8.count <= 160 && !id.hasPrefix("-") && id.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "-._:/+".contains($0))
            } && seen.insert(id).inserted
        }
    }
}
