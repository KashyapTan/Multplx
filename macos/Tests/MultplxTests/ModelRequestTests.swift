import SwiftUI
import Testing
@testable import Multplx

private actor ModelPeer: NativeHostTransport {
    var snapshot: NativeHostSnapshot
    private(set) var writes: [Data] = []
    private var loseReceipt = false
    private var offline = false
    private var reject = false
    private var pending: AsyncStream<Void>?
    private var projectionGate: AsyncStream<Void>?
    private var nextCursor: UInt64?

    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }
    func publish(_ state: NativeHostSnapshot) { snapshot = state }
    func dropReceipt() { loseReceipt = true }
    func rejectNextWrite() { reject = true }
    func setOffline(_ offline: Bool) { self.offline = offline }
    func overtakeNextProjection() -> AsyncStream<Void>.Continuation {
        let (stream, finish) = AsyncStream<Void>.makeStream()
        projectionGate = stream
        return finish
    }

    func holdNextReply() -> AsyncStream<Void>.Continuation {
        let (stream, finish) = AsyncStream<Void>.makeStream()
        pending = stream
        return finish
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch frame?["op"] as? String {
        case "hello", "snapshot":
            if offline { throw NativeHostError.disconnected }
            var state = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
            if let gate = projectionGate {
                projectionGate = nil
                let cursor = snapshot.cursor + 1
                nextCursor = cursor
                observe(.changed(owner: snapshot.ownerID, cursor: cursor))
                for await _ in gate { break }
            } else if let nextCursor {
                state["cursor"] = nextCursor
            }
            // Masked labels are intentionally omitted from cached Swift snapshots.
            if var providers = state["providers"] as? [[String: Any]], !providers.isEmpty {
                providers[0]["account_display"] = "ka…@ex…"
                state["providers"] = providers
            }
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": state])
        case "choose_models":
            writes.append(request)
            if let gate = pending {
                pending = nil
                for await _ in gate { break }
            }
            if reject {
                reject = false
                return Data(#"{"v":1,"type":"error","id":"\#(id)","code":"blocked","message":"Review selections"}"#.utf8)
            }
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

    @Test func modalLaterKeepsDraftWithoutSubmittingOrReusingChangedAuthority() async throws {
        let peer = ModelPeer(fixture())
        let (chat, review) = try await open(peer)
        let decisions = chat.modelDecisions
        var draft = decisions.draft(for: review)
        for choice in choices { draft[choice.taskID] = choice }
        decisions.postpone(draft)
        #expect(decisions.draft(for: review).choices == choices)
        #expect(decisions.isCurrent(review))
        #expect(await peer.writes.isEmpty)

        let changed = try current(fixture(account: "different-binding"))
        #expect(decisions.draft(for: changed).choices == [choices[0]])
        let replaced = try current(fixture(generation: 2))
        #expect(decisions.draft(for: replaced).choices.isEmpty)

        var resolved = fixture()
        resolved.modelRequests = []
        await peer.publish(resolved)
        await chat.refresh()
        #expect(decisions.draft(for: review).choices.isEmpty)
        #expect(await peer.writes.isEmpty)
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

    @Test(arguments: [false, true])
    func savedBatchDismissesAtReceiptCursorWhenAWorkerEventOvertakesItsProjection(_ cancel: Bool) async throws {
        let peer = ModelPeer(fixture())
        let (chat, review) = try await open(peer)
        let gate = await peer.overtakeNextProjection()
        defer { gate.finish() }
        let send = Task { await chat.modelDecisions.send(review, choices: cancel ? [] : choices, cancel: cancel) }
        let deadline = ContinuousClock.now + .seconds(3)
        // The fixture receipt is at the original cursor, so only the newer
        // worker event can raise the write fence while the page is held.
        while chat.isReady {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(chat.hasLiveSnapshot && chat.modelDecisions.sending.contains(review.request))
        gate.finish()
        #expect(await send.value)
        #expect(chat.snapshot?.modelRequests.isEmpty == true)
        #expect(chat.modelDecisions.unconfirmed.isEmpty)
        #expect(!(await chat.modelDecisions.send(review, choices: choices, cancel: false)))
        #expect(await peer.writes.count == 1)
    }

    @Test func receiptRequiresMatchingOwnerTargetCursorAndFullBatchRemoval() throws {
        var state = fixture()
        let review = try current(state)
        let request = review.request
        let saved = NativeReceipt(id: "response", cursor: state.cursor, status: "saved", message: "")
        #expect(!review.confirms(saved, in: state))
        state.modelRequests = [.init(id: "replacement", revision: "next", target: request.target,
                                     items: [request.items[1]], options: request.options)]
        #expect(!review.confirms(saved, in: state))
        let other = NativeModelRequest.Item(id: "other", name: "Other", role: "reviewer", reason: "Choose")
        state.modelRequests = [.init(id: "unrelated", revision: "next", target: request.target,
                                     items: [other], options: request.options)]
        #expect(review.confirms(saved, in: state))
        let ahead = NativeReceipt(id: "response", cursor: state.cursor + 1, status: "saved", message: "")
        let unknown = NativeReceipt(id: "response", cursor: state.cursor, status: "uncertain", message: "")
        #expect(!review.confirms(ahead, in: state))
        #expect(!review.confirms(unknown, in: state))
        var changed = fixture(generation: 2)
        changed.modelRequests = []
        #expect(!review.confirms(saved, in: changed))
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        fields["owner_id"] = "new-owner"
        let replaced = try JSONDecoder().decode(NativeHostSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(!review.confirms(saved, in: replaced))
        var epoch = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request.target)) as? [String: Any])
        epoch["epoch"] = request.target.epoch + 1
        let target = try JSONDecoder().decode(NativeTarget.self, from: JSONSerialization.data(withJSONObject: epoch))
        state.agents[1] = .init(target: target, name: "Checkout", role: "coordinator", provider: "codex", state: "busy")
        #expect(!review.confirms(saved, in: state))
    }

    @Test(arguments: [false, true])
    func blockedReportingRouteKeepsCancelAndRestoresCompatibleModelDraft(_ cancel: Bool) async throws {
        var state = fixture()
        let target = state.agents[2].target
        let batch = state.modelRequests[0]
        let item = NativeModelRequest.Item(id: target.taskID, name: "Inspect", role: "reviewer", reason: "Choose")
        state.modelRequests = [.init(id: batch.id, revision: batch.revision, target: batch.target,
                                     items: [item], options: batch.options)]
        state.agents[2] = .init(target: target, name: item.name, role: item.role, provider: "pending",
                                state: "blocked", parentID: batch.target.conversationID)
        let peer = ModelPeer(state)
        let (chat, initial) = try await open(peer)
        let decisions = chat.modelDecisions
        var draft = ModelPickerDraft(initial)
        let choice = item.initialChoice(for: batch.options[1])
        draft[item.id] = choice
        let reason = cancel ? "A coordinator has closed. Cancel outstanding work in Tasks."
            : "Restore the archived coordinator in Tasks before sending more work."
        var blocked = state
        if cancel {
            blocked.agents[1] = .init(target: batch.target, name: "Checkout", role: "coordinator",
                                      provider: "codex", state: "failed", parentID: "main")
        }
        blocked.agents[2].reportingBlocker = reason
        await peer.publish(blocked)
        await chat.refresh()
        draft.reconcile(try current(#require(chat.snapshot)))
        #expect(draft.review.startBlocker == reason)
        #expect(!draft.review.permits([choice]))
        #expect(!(await decisions.send(initial, choices: [choice], cancel: false)))
        #expect(!(await decisions.send(draft.review, choices: [choice], cancel: false)))
        #expect(await peer.writes.isEmpty)
        if cancel {
            #expect(await decisions.send(draft.review, choices: [], cancel: true))
        } else {
            await peer.publish(state)
            await chat.refresh()
            draft.reconcile(try current(#require(chat.snapshot)))
            #expect(draft.review.startBlocker == nil)
            #expect(draft.choices == [choice])
            #expect(await decisions.send(draft.review, choices: draft.choices, cancel: false))
        }
        #expect(await peer.writes.count == 1)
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

    private func current(_ snapshot: NativeHostSnapshot) throws -> ModelReview {
        try #require(ModelReview(snapshot.modelRequests[0], in: snapshot))
    }

    @Test func preservesBothProvidersAcrossMetadataRefreshAndReorderedCatalog() throws {
        var snapshot = fixture()
        let request = snapshot.modelRequests[0]
        var draft = try ModelPickerDraft(current(snapshot))
        draft["first"] = .init(taskID: "first", optionID: "a", effort: "high")
        draft["second"] = choices[1]
        let original = draft.choices
        snapshot.providers[0].version = "new"
        snapshot.providers[0].accountDisplay = "ke…@ex…"
        snapshot.agents[1] = .init(target: request.target, name: "New label", role: "coordinator",
                                   provider: "codex", state: "idle")
        let cosmetic = try current(snapshot)
        #expect(draft.review.sameAuthority(as: cosmetic))
        draft.reconcile(cosmetic)
        #expect(draft.review.sender == "New label")
        #expect(draft.choices == original)

        var items = request.items
        items[0].suggested = ["b"]
        snapshot.modelRequests = [.init(id: request.id, revision: "new", target: request.target,
                                        items: items.reversed(), options: request.options.reversed())]
        draft.reconcile(try current(snapshot))
        #expect(draft.choices == Array(original.reversed()))
        #expect(draft.changes.isEmpty)
        let response = try #require(ModelResponse(draft.review.request, choices: draft.choices, cancel: false))
        #expect(response.revision == "new")
    }

    @Test func transientProviderAndModelGapsHoldOnlyTheAffectedChoice() throws {
        let original = try current(fixture())
        var draft = ModelPickerDraft(original)
        for choice in choices { draft[choice.taskID] = choice }
        var snapshot = fixture()
        snapshot.providers = [.init(id: "cursor", state: "connecting", executionBlocked: true)]
        let checking = try current(snapshot)
        draft.reconcile(checking)
        #expect(draft.choices == [choices[0]])
        #expect(draft.changes["second"] == .provider)
        #expect(!checking.permits(choices))
        #expect(checking.matches(for: original.request.items[1], search: "cursor").isEmpty)
        draft.reconcile(original)
        #expect(draft.choices == choices)

        draft.reconcile(try current(fixture(empty: true)))
        #expect(draft.choices.isEmpty)
        #expect(draft.changes["first"] == .model)
        draft.reconcile(original)
        #expect(draft.choices == choices)

        draft.reconcile(checking)
        draft.reconcile(try current(fixture(account: "replacement")))
        #expect(draft.changes["second"] == .account)
        #expect(draft.choices == [choices[0]])
        draft.reconcile(original)
        #expect(draft["second"] == nil)
        draft["second"] = choices[1]
        #expect(draft.choices == choices)
    }

    @Test func changedAssignmentAndEffortRequireNewSelectionsOnlyForAffectedTasks() throws {
        var snapshot = fixture()
        let original = try current(snapshot)
        let request = original.request
        var draft = ModelPickerDraft(original)
        for choice in choices { draft[choice.taskID] = choice }
        var items = request.items
        items[1] = .init(id: "second", name: "Other work", role: "researcher", reason: "Review this change")
        snapshot.modelRequests = [.init(id: request.id, revision: "r2", target: request.target,
                                        items: items, options: request.options)]
        draft.reconcile(try current(snapshot))
        #expect(draft.choices == [choices[0]])
        #expect(draft.changes["second"] == .assignment)
        draft["second"] = choices[1]
        var options = request.options
        options[1] = .init(id: "b", provider: "codex", model: "gpt-6-luna", efforts: ["low"])
        snapshot.modelRequests = [.init(id: request.id, revision: "r3", target: request.target,
                                        items: items, options: options)]
        draft.reconcile(try current(snapshot))
        #expect(draft.choices == [choices[1]])
        #expect(draft.changes["first"] == .model)
        draft["first"] = choices[0]
        #expect(draft["first"] == nil)
        draft["first"] = .init(taskID: "first", optionID: "b", effort: "low")
        #expect(draft.choices.count == 2)
        draft.reconcile(try current(fixture(generation: 2)))
        #expect(draft.choices.isEmpty)
        #expect(draft.changes.values.allSatisfy { $0 == .assignment })
    }

    @Test func explicitRejectionRefreshesWithoutRetryingOrClaimingUncertainDelivery() async throws {
        let peer = ModelPeer(fixture())
        let (chat, original) = try await open(peer)
        let decisions = chat.modelDecisions
        await peer.publish(fixture(revision: "replacement"))
        await peer.rejectNextWrite()
        #expect(!(await decisions.send(original, choices: choices, cancel: false)))
        #expect(decisions.unconfirmed.isEmpty)
        #expect(chat.snapshot?.modelRequests.first?.revision == "replacement")
        #expect(await peer.writes.count == 1)
    }

    @Test func outstandingWriteAndMissingReceiptAreBoundToTheBatchAcrossRevisions() async throws {
        let peer = ModelPeer(fixture())
        let (chat, original) = try await open(peer)
        let decisions = chat.modelDecisions
        await peer.dropReceipt()
        let gate = await peer.holdNextReply()
        defer { gate.finish() }
        let first = Task { await decisions.send(original, choices: choices, cancel: false) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await peer.writes.isEmpty {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        await peer.publish(fixture(revision: "changed"))
        await chat.refresh()
        let updated = try current(#require(chat.snapshot))
        #expect(decisions.sending.contains(updated.request))
        #expect(!(await decisions.send(updated, choices: choices, cancel: false)))
        #expect(!(await decisions.send(updated, choices: [], cancel: true)))
        gate.finish()
        #expect(!(await first.value))
        #expect(decisions.unconfirmed.contains(updated.request))
        await peer.publish(fixture(revision: "changed-again"))
        await chat.refresh()
        let latest = try current(#require(chat.snapshot))
        #expect(!(await decisions.send(latest, choices: choices, cancel: false)))
        #expect(await peer.writes.count == 1)
        await decisions.reconcile(latest)
        #expect(await decisions.send(latest, choices: choices, cancel: false))
        #expect(await peer.writes.count == 2)
    }

    @Test func externallyResolvedBatchUsesWorkerEvidenceAndCannotBeResubmitted() async throws {
        var snapshot = fixture()
        let target = AgentFixture.target("leaf")
        let request = snapshot.modelRequests[0]
        let item = NativeModelRequest.Item(id: target.taskID, name: "Review", role: "reviewer", reason: "Choose")
        snapshot.modelRequests = [.init(id: request.id, revision: request.revision, target: request.target,
                                        items: [item], options: request.options)]
        snapshot.agents[2] = .init(target: target, name: item.name, role: item.role, provider: "pending",
                                   state: "blocked", parentID: "scope")
        let peer = ModelPeer(snapshot)
        let (chat, review) = try await open(peer)
        let decisions = chat.modelDecisions
        snapshot.modelRequests = []
        for (state, outcome) in [("cancelled", "The task was cancelled."),
                                 ("completed", "The task is complete."),
                                 ("busy", "A model has already been selected.")] {
            snapshot.agents[2] = .init(target: target, name: item.name, role: item.role, provider: "cursor",
                                       state: state, parentID: "scope", requestedModel: "selected")
            await peer.publish(snapshot)
            await chat.refresh()
            #expect(decisions.status(for: review) == .closed(outcome))
            #expect(!(await decisions.send(review, choices: [item.initialChoice(for: request.options[0])], cancel: false)))
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func mountedPickerKeepsSelectionsAcrossOfflineAndSubmitsLatestRevisionOnce() async throws {
        let peer = ModelPeer(fixture())
        let (chat, review) = try await open(peer)
        let view = HostedView(ModelRequestPicker(review: review, decisions: chat.modelDecisions)
            .environment(\.colorScheme, .dark), width: 488, height: 458)
        defer { view.close() }
        try await view.wait(for: "model search") { view.views(NSTextField.self).contains(where: \.isEditable) }
        try view.click(CGPoint(x: 100, y: 255))
        try await Task.sleep(for: .milliseconds(100))
        try view.click(CGPoint(x: 100, y: 348))
        try await Task.sleep(for: .milliseconds(100))
        await peer.setOffline(true)
        await chat.refresh()
        #expect(chat.modelDecisions.status(for: review) == .waiting)
        try view.click(CGPoint(x: 412, y: 423))
        #expect(await peer.writes.isEmpty)
        await peer.publish(fixture(revision: "reconnected"))
        await peer.setOffline(false)
        await chat.refresh()
        try await Task.sleep(for: .milliseconds(100))
        try view.click(CGPoint(x: 412, y: 423))
        try await view.wait(for: "updated models saved") { chat.snapshot?.modelRequests.isEmpty == true }
        #expect(await peer.writes.count == 1)
        let data = try #require(await peer.writes.first)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["revision"] as? String == "reconnected")
        #expect((body["choices"] as? [[String: String]])?.compactMap { $0["option_id"] } == ["b", "c"])
    }
}
