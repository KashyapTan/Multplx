import SwiftUI
import Testing
@testable import Multplx

private actor ModelPeer: NativeHostTransport {
    var snapshot: NativeHostSnapshot
    private(set) var writes: [Data] = []
    private var loseReceipt = false

    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }
    func publish(_ state: NativeHostSnapshot) { snapshot = state }
    func dropReceipt() { loseReceipt = true }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch frame?["op"] as? String {
        case "hello", "snapshot":
            var state = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
            // Masked labels are intentionally omitted from cached Swift snapshots.
            if var providers = state["providers"] as? [[String: Any]], !providers.isEmpty {
                providers[0]["account_display"] = "ka…@ex…"
                state["providers"] = providers
            }
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": state])
        case "choose_models":
            writes.append(request)
            if loseReceipt {
                loseReceipt = false
                throw NativeHostError.disconnected
            }
            snapshot.modelRequests = []
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":1,"status":"saved","message":"Saved"}"#.utf8)
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor @Suite(.serialized)
struct ModelRequestTests {
    private func fixture(revision: String = "r1", account: String = "private-binding",
                         generation: UInt64 = 1, empty: Bool = false) -> NativeHostSnapshot {
        var snapshot = AgentFixture.snapshot()
        let target = AgentFixture.target("scope", generation: generation, turn: "current-turn")
        snapshot.agents[1] = NativeAgent(target: target, name: "Checkout", role: "coordinator", provider: "codex",
                                         state: "busy", parentID: "main")
        snapshot.providers = [.init(id: "cursor", state: "connected", account: account)]
        snapshot.modelRequests = [.init(id: "batch", revision: revision, target: target, items: [
            .init(id: "first", name: "Review the checkout flow", role: "reviewer",
                  reason: "Several available models match this request.", suggested: ["b", "c"]),
            .init(id: "second", name: "Fix the layout", role: "implementer",
                  reason: "The requested model is unavailable.")
        ], options: empty ? [] : [
            .init(id: "a", provider: "claude", model: "opus", efforts: ["high"]),
            .init(id: "b", provider: "codex", model: "gpt-6-luna", efforts: ["low", "xhigh"]),
            .init(id: "c", provider: "cursor", model: "gpt-6-luna", efforts: [])
        ])]
        return snapshot
    }

    private var choices: [ModelResponse.Choice] {
        [.init(taskID: "first", optionID: "b", effort: "xhigh"), .init(taskID: "second", optionID: "c")]
    }

    private func open(_ peer: ModelPeer) async throws -> (ChatController, ModelReview) {
        let chat = ChatController()
        chat.bind(host: NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                        transport: peer))
        await chat.refresh()
        let request = try #require(chat.snapshot?.modelRequests.first)
        return try (chat, #require(ModelReview(request, in: chat.snapshot)))
    }

    @Test func dynamicControlsKeepIndependentIDsAndGroupLabels() throws {
        let model = ModelControl(id: "thinking", name: "Thinking", category: "thought_level",
            current: "true", values: ["true", "false"], groups: ["true": ["Modes", "Recommended"]])
        let mode = ModelControl(id: "style", name: "Style", category: "thought_level", values: ["auto", "fixed"])
        let other = ModelControl(id: "future", name: "Other", values: [])
        let controls = [model, mode, other]
        #expect(model.title("true") == "Modes › Recommended › true")
        #expect(model.defaultLabel.contains("Recommended"))
        #expect(!ModelControl.supports(["future": "manual"], controls: controls))
        #expect(!ModelControl.supports(["thought_level": "true"], controls: controls))
        var provider = NativeProviderInfo(id: "cursor", state: "connected")
        provider.controls["next"] = controls
        provider.efforts["next"] = ["adaptive", "high", "adaptive"]
        var role = ModelChoice(harness: .cursor, model: "next", effort: "adaptive")
        provider.account = "cli:first-team"
        role.binding = ModelChoice.binding(for: provider)
        #expect(role.binding?.count == 64)
        #expect(!role.changedAccount(provider))
        provider.account = "cli:second-team"
        #expect(role.changedAccount(provider))
        role.setOption("thinking", "false")
        role.setOption("style", "auto")
        #expect(role.efforts(in: provider) == ["adaptive", "high"])
        #expect(role.supportsOptions(in: provider))
        #expect(try JSONDecoder().decode(ModelChoice.self, from: JSONEncoder().encode(role)) == role)
        let original = try #require(fixture().modelRequests.first)
        let option = NativeModelRequest.Option(id: "o", provider: "cursor", model: "next",
                                                efforts: ["adaptive"], controls: controls)
        let request = NativeModelRequest(id: "request", revision: "v", target: original.target,
                                         items: [original.items[0]], options: [option])
        var selection = ModelResponse.Choice(taskID: request.items[0].id, optionID: "o", effort: role.effort,
                                             options: role.options)
        #expect(ModelResponse(request, choices: [selection], cancel: false) != nil)
        selection.setOption("thinking", "auto")
        #expect(ModelResponse(request, choices: [selection], cancel: false) == nil)
        selection.setOption("thinking", nil)
        #expect(selection.options == ["style": "auto"])
        selection.setOption("style", nil)
        #expect(selection.options == nil)

        let tier = ModelControl(id: "serviceTier", name: "Service tier", values: ["basic", "fast"])
        let codex = NativeModelRequest.Option(id: "c", provider: "codex", model: "next", efforts: [],
                                              controls: [tier])
        let prompt = NativeModelRequest(id: "r", revision: "v", target: original.target,
                                        items: [original.items[0]], options: [codex])
        let choice = ModelResponse.Choice(taskID: original.items[0].id, optionID: "c", options: ["serviceTier": "fast"])
        let response = try #require(ModelResponse(prompt, choices: [choice], cancel: false))
        let data = try NativeRequest(id: "test", operation: "choose_models", payload: response).bytes()
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let choices = try #require(body["choices"] as? [[String: Any]])
        #expect(choices.first?["options"] as? [String: String] == ["serviceTier": "fast"])
    }

    @Test func onlyHostOptionsCanBeChosenOncePerItem() async throws {
        let (chat, review) = try await open(ModelPeer(fixture()))
        let request = review.request
        let item = request.items[0]
        #expect(review.roleAndMatch(for: item) == "Reviewer · Matches GPT 6 Luna")
        let second = request.items[1]
        #expect(review.roleAndMatch(for: second) == "Implementer")
        #expect(review.prompt(for: second, choice: nil) == second.reason)
        #expect(review.prompt(for: second, choice: choices[0]) == second.reason)
        #expect(review.prompt(for: second, choice: choices[1]) == nil)
        #expect(review.matches(for: item, search: "").map(\.id) == ["b", "c", "a"])
        #expect(review.matches(for: item, search: "GPT 6 Luna cursor").map(\.id) == ["c"])
        #expect(review.detail(request.options[2]) == "Cursor · ka…@ex…")
        #expect(review.matches(for: item, search: "private-binding").isEmpty)
        #expect(ModelResponse(request, choices: [choices[0]], cancel: false) == nil)
        #expect(ModelResponse(request, choices: [choices[1], choices[1]], cancel: false) == nil)
        #expect(ModelResponse(request, choices: choices, cancel: true) == nil)
        for option in ["missing", "a", "c"] {
            let invalid = ModelResponse.Choice(taskID: "first", optionID: option, effort: "xhigh")
            #expect(ModelResponse(request, choices: [invalid, choices[1]], cancel: false) == nil)
        }
        var state = try #require(chat.snapshot)
        state.modelRequests.append(request)
        #expect(throws: NativeHostError.invalidFrame) { try state.validate() }
        let worker = NativeAgent(target: AgentFixture.target("leaf"), name: "Fix", role: "implementer",
                                 provider: "pending", state: "blocked")
        #expect(!worker.allowsConversation && !chat.showsComposer(for: worker))
        #expect(worker.portfolioLabel == "Awaiting model")
    }

    @Test func duplicateTasksUseProjectThenVisibleOrderWithoutChangingWireIdentity() async throws {
        let original = try #require(fixture().modelRequests.first)
        let first = NativeModelRequest.Item(id: "private-a", name: "Review", role: "reviewer",
            reason: "Unavailable", projectName: "Store", suggestedEffort: "low")
        var second = NativeModelRequest.Item(id: "private-b", name: "Review", role: "reviewer",
            reason: "Unavailable", projectName: "Website", suggestedEffort: "xhigh")
        func request() -> NativeModelRequest {
            .init(id: original.id, revision: original.revision, target: original.target,
                  items: [first, second], options: original.options)
        }
        #expect(request().title(for: first) == "Store · Review")
        #expect(request().title(for: second) == "Website · Review")
        second.projectName = "Store"
        #expect(request().title(for: first) == "1 · Review")
        #expect(request().title(for: second) == "2 · Review")
        let codex = original.options[1]
        #expect(first.initialChoice(for: codex) == .init(taskID: first.id, optionID: "b", effort: "low"))
        #expect(second.initialChoice(for: codex) == .init(taskID: second.id, optionID: "b", effort: "xhigh"))
        #expect(second.initialChoice(for: original.options[2]).effort == nil)
        var state = fixture()
        state.modelRequests = [request()]
        let (_, review) = try await open(ModelPeer(state))
        #expect(review.request.items == [first, second])
    }

    @Test func exactNestedRecipientAndAtomicWirePayload() async throws {
        let peer = ModelPeer(fixture())
        let (chat, review) = try await open(peer)
        let decisions = chat.modelDecisions
        #expect(await decisions.send(review, choices: choices, cancel: false))
        #expect(!decisions.isCurrent(review))
        #expect(!(await decisions.send(review, choices: [], cancel: true)))
        let writes = await peer.writes
        #expect(writes.count == 1)
        let data = try #require(writes.first)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(body.keys) == ["v", "id", "op", "target", "request_id", "revision", "choices", "cancel"])
        #expect(body["request_id"] as? String == "batch" && body["revision"] as? String == "r1")
        #expect(body["cancel"] as? Bool == false)
        #expect(body["choices"] as? [[String: String]] == [
            ["task_id": "first", "option_id": "b", "effort": "xhigh"],
            ["task_id": "second", "option_id": "c"]
        ])
        #expect(try JSONDecoder().decode(NativeTargetPayload.self, from: data).target == review.request.target)
        #expect(chat.snapshot?.modelRequests.isEmpty == true)
    }

    @Test func staleRevisionAccountOrAttemptCannotRetargetAnOpenSheet() async throws {
        for replacement in [fixture(revision: "r2"), fixture(account: "new"), fixture(generation: 2)] {
            let peer = ModelPeer(fixture())
            let (chat, review) = try await open(peer)
            await peer.publish(replacement)
            await chat.refresh()
            #expect(!chat.modelDecisions.isCurrent(review))
            #expect(!(await chat.modelDecisions.send(review, choices: choices, cancel: false)))
            #expect(!(await chat.modelDecisions.send(review, choices: [], cancel: true)))
            #expect(await peer.writes.isEmpty)
        }
    }

    @Test func dismissReopenAndExplicitCancellationEvenWithNoModels() async throws {
        let peer = ModelPeer(fixture(empty: true))
        let (chat, review) = try await open(peer)
        await chat.refresh()
        #expect(chat.modelDecisions.isCurrent(review))
        let (reopened, again) = try await open(peer)
        #expect(review == again)
        #expect(await peer.writes.isEmpty)
        let state = reopened.modelDecisions
        await peer.dropReceipt()
        #expect(!(await state.send(again, choices: [], cancel: true)))
        #expect(state.unconfirmed.contains(again.request))
        #expect(!(await state.send(again, choices: [], cancel: true)))
        #expect(await peer.writes.count == 1)
        await state.reconcile(again)
        #expect(await state.send(again, choices: [], cancel: true))
        let data = try #require(await peer.writes.last)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["cancel"] as? Bool == true)
        #expect((body["choices"] as? [Any])?.isEmpty == true)
    }

    @Test func singleRequestCanWaitInInboxWithoutAResponse() async throws {
        var state = fixture()
        let request = state.modelRequests[0]
        state.modelRequests = [.init(id: request.id, revision: request.revision, target: request.target,
                                     items: [request.items[0]], options: request.options)]
        let peer = ModelPeer(state)
        let (chat, review) = try await open(peer)
        let view = HostedView(ModelRequestPicker(review: review, decisions: chat.modelDecisions)
            .environment(\.colorScheme, .dark), width: 488, height: 458)
        defer { view.close() }
        try await view.wait(for: "model search") { view.views(NSTextField.self).contains(where: \.isEditable) }
        try view.click(CGPoint(x: 330, y: 423))
        await chat.refresh()
        #expect(chat.snapshot?.modelRequests == state.modelRequests)
        #expect(await peer.writes.isEmpty)
    }

    @Test func nativePickerAdvancesAndStartsOnlyOnExplicitSubmit() async throws {
        let peer = ModelPeer(fixture())
        let (chat, review) = try await open(peer)
        let view = HostedView(ModelRequestPicker(review: review, decisions: chat.modelDecisions)
            .environment(\.colorScheme, .dark), width: 488, height: 458)
        defer { view.close() }
        try await view.wait(for: "model search") { view.views(NSTextField.self).contains(where: \.isEditable) }
        #expect(view.host.fittingSize.width <= 488)
        #expect(view.host.fittingSize.height <= 458)
        // Click the two different provider rows in the fixed-size sheet.
        try view.click(CGPoint(x: 100, y: 255))
        try await Task.sleep(for: .milliseconds(100))
        try view.click(CGPoint(x: 100, y: 348))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await peer.writes.isEmpty)
        try view.click(CGPoint(x: 412, y: 423))
        try await view.wait(for: "saved model choices") { chat.snapshot?.modelRequests.isEmpty == true }
        let data = try #require(await peer.writes.first)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["choices"] as? [[String: String]] == [
            ["task_id": "first", "option_id": "b"],
            ["task_id": "second", "option_id": "c"]
        ])
    }
}
