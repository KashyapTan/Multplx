import CryptoKit
import SwiftUI

// This is a local reading position. The opaque key follows an assignment
// through owner restarts and turns, never through an account or brief change.
struct ResumePoint: Codable, Equatable, Identifiable {
    let id: String
    let tab: String
    let message: String?
    let date: Date

    static func key(_ agent: NativeAgent, in state: NativeHostSnapshot) -> String {
        key(fields(agent, in: state))
    }

    fileprivate static func fields(_ agent: NativeAgent, in state: NativeHostSnapshot) -> [String?] {
        let target = agent.target
        let account = state.providers.first { $0.id == agent.provider }
        return [state.homeID, target.homeID, target.conversationID, target.taskID,
                target.attemptID, String(target.generation), String(target.revision),
                agent.projectID, agent.provider, account?.account, account?.authSource]
    }

    fileprivate static func key(_ fields: [String?]) -> String {
        var bytes = Data()
        for field in fields {
            guard let field else {
                bytes.append(contentsOf: "-1:".utf8)
                continue
            }
            bytes.append(contentsOf: "\(field.utf8.count):".utf8)
            bytes.append(contentsOf: field.utf8)
        }
        let digits = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: bytes) {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 15)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    func resolve(in state: NativeHostSnapshot, agent: NativeAgent) -> AgentWorkspaceTab? {
        guard agent.target.ownerID == state.ownerID,
              state.agents.contains(agent),
              id == Self.key(agent, in: state) else { return nil }
        return recordedTab(in: agent)
    }

    // A displayed pair already has an exact binding from points(in:defaults:).
    // Only the action needs to resolve that binding again against live data.
    func recordedTab(in agent: NativeAgent) -> AgentWorkspaceTab? {
        if let message {
            // A grouped activity has a stable transcript ID of its own.
            // Pending sends never enter this recorded projection.
            guard agent.messages.filter({ $0.id == message }).count <= 1,
                  ChatTranscript.rows(for: agent).filter({ $0.id == message }).count == 1 else { return nil }
        }
        return AgentWorkspaceTab(rawValue: tab)
    }
}

@MainActor @Observable final class ResumePointsStore {
    private var revision = 0
    private struct Entry {
        let fields: [String?]
        let key: String
        var point: ResumePoint?
    }

    // Cache only the current roster's position metadata, including misses.
    // Always return the fresh agent and recheck its message at navigation.
    @ObservationIgnored private var source: UserDefaults?
    @ObservationIgnored private var cache = [String: Entry]()

    func clearCache() {
        source = nil
        cache.removeAll()
    }

    func points(in state: NativeHostSnapshot, defaults: UserDefaults) -> [(NativeAgent, ResumePoint)] {
        _ = revision
        if source !== defaults {
            source = defaults
            cache.removeAll()
        }
        var positions = [(NativeAgent, ResumePoint)]()
        for agent in state.agents {
            let fields = ResumePoint.fields(agent, in: state)
            if let entry = cache[agent.id], entry.fields == fields {
                if let point = entry.point { positions.append((agent, point)) }
                continue
            }
            let key = ResumePoint.key(fields)
            let point = defaults.data(forKey: "widgets.resume." + key)
                .flatMap { try? JSONDecoder().decode(ResumePoint.self, from: $0) }
                .flatMap { $0.id == key ? $0 : nil }
            cache[agent.id] = Entry(fields: fields, key: key, point: point)
            if let point { positions.append((agent, point)) }
        }
        if cache.count > state.agents.count {
            let current = Set(state.agents.map(\.id))
            cache = cache.filter { current.contains($0.key) }
        }
        return positions.sorted { $0.1.date > $1.1.date }
    }

    func record(_ point: ResumePoint, defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(point) else { return }
        defaults.set(data, forKey: "widgets.resume." + point.id)
        if source === defaults, let chat = cache.first(where: { $0.value.key == point.id })?.key {
            cache[chat]?.point = point
        }
        revision &+= 1
    }
}

// Retain the last observed row across tab switches without writing to disk
// on each scroll. Only the selected agent workspace installs these hooks.
@MainActor final class ResumePointsVisit {
    let id: String
    var message: String?
    var destination: String?

    init(id: String, message: String? = nil) {
        self.id = id
        self.message = message
        destination = message
    }

    func scrollID(for rows: [ChatMessage]) -> String? {
        guard let destination, let row = rows.first(where: { $0.id == destination }) else { return nil }
        self.destination = nil
        return ChatMessageGroup(first: row).id
    }
}

struct ResumeVisibleMessage: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        let next = nextValue()
        if value == nil { value = next }
    }
}

extension View {
    @ViewBuilder func resumePosition(_ message: String, viewport: CGFloat?) -> some View {
        if let viewport {
            background {
                GeometryReader { geometry in
                    let frame = geometry.frame(in: .scrollView)
                    let visible = frame.maxY > 0 && frame.minY < viewport
                    Color.clear.preference(key: ResumeVisibleMessage.self, value: visible ? message : nil)
                }
            }
        } else { self }
    }

    /// The same reader owns explicit resume jumps and new local submissions.
    /// A refresh, streamed reply or delivery transition must leave readers in place.
    @MainActor func resumeReader(_ visit: ResumePointsVisit?, messages: [ChatMessage], submissions: ChatDrafts) -> some View {
        let latest = ChatSubmissionAnchor(owner: ObjectIdentifier(submissions), id: submissions.latestSubmissionID)
        return ScrollViewReader { proxy in
            self.onAppear {
                if let id = visit?.scrollID(for: messages) { proxy.scrollTo(id, anchor: .top) }
            }
            .onChange(of: latest) { previous, next in
                if let id = next.destination(after: previous, in: messages) {
                    proxy.scrollTo(id, anchor: .bottom)
                }
            }
            .onPreferenceChange(ResumeVisibleMessage.self) { id in
                if let visit, let id, messages.contains(where: { $0.id == id }) { visit.message = id }
            }
        }
    }
}

struct ChatSubmissionAnchor: Equatable {
    let owner: ObjectIdentifier
    let id: String?

    func destination(after previous: Self, in messages: [ChatMessage]) -> String? {
        guard owner == previous.owner, let id, id != previous.id,
              messages.contains(where: { $0.role == .user && $0.id == id }) else { return nil }
        return id
    }
}

extension GraphAgentSelection {
    @MainActor func visit(in workspace: Workspace, agent: NativeAgent) -> ResumePointsVisit? {
        guard workspace.resumePointsEnabled, let state = workspace.host.snapshot,
              state.agents.contains(agent) else { return nil }
        let key = ResumePoint.key(agent, in: state)
        // A selected tab can outlive a change of default project or account.
        // Never apply its pending transcript jump to the new binding.
        if let resumeVisit { return resumeVisit.id == key ? resumeVisit : nil }
        let visit = ResumePointsVisit(id: key)
        resumeVisit = visit
        return visit
    }
}
