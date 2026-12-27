import Foundation
import Testing
@testable import Multplx

struct PersistentEffortTests {
    private func catalog() -> NativeProviderInfo {
        NativeProviderInfo(id: "codex", state: "connected", models: ["alpha", "beta"],
                           account: "cli:synthetic", version: "test", authSource: "cli",
                           supportsCLILogin: true, roles: ["orchestrator", "implementer", "researcher"],
                           efforts: ["alpha": ["persistent", "high", "ultra", "custom", "persistent"],
                                     "beta": ["high", "ultra"]])
    }

    @Test func persistentIsOrderedOnlyWhenAdvertisedByTheSelectedModel() throws {
        let provider = try JSONDecoder().decode(NativeProviderInfo.self, from: JSONEncoder().encode(catalog()))
        let chosen = ModelChoice(harness: .codex, model: "alpha", effort: "persistent")
        #expect(chosen.efforts(in: provider) == ["high", "ultra", "persistent", "custom"])
        #expect(ModelChoice.effortName(chosen.effort) == "Persistent")
        #expect(ModelChoice.orderedEfforts(["persistent", "low"], providerID: "codex") == ["low", "persistent"])
        #expect(ModelChoice.orderedEfforts(["persistent", "low"], providerID: "cursor") == ["persistent", "low"])
        #expect(ModelChoice(harness: .cursor, model: chosen.model).efforts(in: provider).isEmpty)
        let unsupported = ModelChoice(harness: .codex, model: "beta", effort: "persistent")
        #expect(unsupported.efforts(in: provider) == ["high", "ultra"])
        for role in [ModelRole.primary, .worker, .researcher] {
            #expect(chosen.allowed(in: provider, role: role))
            #expect(!unsupported.allowed(in: provider, role: role))
        }
        var changed = provider
        changed.efforts["alpha"] = ["ultra"]
        #expect(!chosen.allowed(in: changed, role: .worker))
    }

    @Test func persistentSurvivesRoleAndSessionSerializationWithoutChangingOtherChoices() throws {
        let selection = ModelChoice(harness: .codex, model: "alpha", effort: "persistent")
        let defaults = ModelDefaults(primary: selection, worker: selection)
        let saved = try JSONEncoder().encode(defaults)
        let restored = try JSONDecoder().decode(ModelDefaults.self, from: saved)
        #expect(restored == defaults)
        #expect(restored.researcher == nil)
        let prefs = NativePreferences(model: selection.model, effort: selection.effort,
                                      permission: "read_only", permissions: ["read_only"],
                                      editable: true, revision: 7, options: ["serviceTier": "priority"])
        let actual = try JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(prefs))
        #expect(actual == prefs)
        #expect(actual.effort == "persistent")
        #expect(ModelChoice(harness: .codex, model: "alpha").effort == "default")
    }
}
