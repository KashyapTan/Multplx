import Foundation
import Observation

/// The toolbar only needs membership counts, even while a worker streams messages.
struct PortfolioCounts: Equatable {
    let current: Int
    let total: Int?

    init(_ snapshot: PortfolioSnapshot) {
        if let members = snapshot.currentGraphAgents {
            current = members.count
            total = snapshot.tasks.count
        } else {
            current = GraphModel(snapshot).nodes.count { !$0.isRoot && !$0.isHistorical }
            total = nil
        }
    }

    var label: String { current == 1 ? "1 agent" : "\(current) agents" }
}

/// Inputs consumed by PortfolioSnapshot.init(native:home:). Keep all target and
/// evidence fields. The host validates each frame and owns cursor advancement,
/// provider snapshots, Inbox counts and the separate observation clock.
private struct PortfolioInput: Equatable {
    let owner, home, service: String
    let session: String?
    let readOnly: Bool
    let agents: [NativeAgent]
    let projects: [NativeProject]
    let groups: [NativeProjectGroup]
    let questions: [NativeQuestion]
    let evidence: [NativeEvidence]

    init(_ source: NativeHostSnapshot) {
        owner = source.ownerID
        home = source.homeID
        session = source.workspaceSessionID ?? source.main?.id
        service = source.service
        readOnly = source.readOnly
        agents = source.agents
        projects = source.projects
        groups = source.groups
        questions = source.questions
        evidence = source.evidence
    }

    func sharesGraph(with next: Self) -> Bool {
        home == next.home && session == next.session
    }
}

// A view of the same host snapshot used by Chat. Do not create a second
// writer, launcher, broadcaster, polling loop or independent source of truth.
@MainActor
@Observable final class PortfolioStore {
    private(set) var snapshot: PortfolioSnapshot?
    private(set) var counts: PortfolioCounts?
    @ObservationIgnored private var projected: PortfolioInput?
    private var projectionError: String?
    private let host: NativeHostStore?
    @ObservationIgnored var onSnapshot: ((PortfolioSnapshot) -> Void)?

    var error: String? {
        if let projectionError { return projectionError }
        guard let host, let problem = host.problem, host.connectionState != .recovering else { return nil }
        return problem.message
    }
    var isStale: Bool { projectionError != nil || host?.isReady == false }
    var hasLiveProjection: Bool { projectionError == nil && host?.hasLiveSnapshot != false }
    var showsStaleWarning: Bool { !hasLiveProjection && snapshot != nil }
    var lastObservation: Date? {
        if projectionError == nil, let observed = host?.lastObservation { return observed }
        return snapshot?.generatedAt
    }
    var observationAge: TimeInterval? { lastObservation.map { max(0, -$0.timeIntervalSinceNow) } }

    init(preview: Bool = false, host: NativeHostStore? = nil) {
        self.host = preview ? nil : host
        snapshot = preview ? .preview : nil
        counts = snapshot.map(PortfolioCounts.init)
        self.host?.addObserver { [weak self] current in self?.apply(current) }
    }

    func canRead(_ item: SentAttachment) -> Bool {
        hasLiveProjection && host?.canRead(item) == true
    }

    func preview(_ item: SentAttachment) async -> FilePreviewResult {
        guard let host, canRead(item) else { return .failure(.unavailable) }
        return await host.preview(item)
    }

    private func apply(_ current: NativeHostSnapshot) {
        guard let host else { return }
        let input = PortfolioInput(current)
        guard input != projected || projectionError != nil else { return }
        do {
            var updated = try PortfolioSnapshot(native: current, home: host.home)
            let ids = updated.tasks.map(\.id) + updated.nativeChildren.map(\.id)
            if projected?.sharesGraph(with: input) == true,
               let deck = snapshot?.orbitIndices, deck.count == ids.count + 1,
               ids.allSatisfy({ deck[$0] != nil }) {
                updated.orbitIndices = deck
            } else {
                #if MULTPLX_UI_TESTS
                let defaults = NativeUITestHome.preferences
                #else
                let defaults = UserDefaults.standard
                #endif
                updated.orbitIndices = OrbitDeck.assign(ids, home: current.orbitDeckScope(home: updated.home), defaults: defaults)
            }
            projected = input
            if projectionError != nil { projectionError = nil }
            let newCounts = PortfolioCounts(updated)
            if newCounts != counts { counts = newCounts }
            snapshot = updated
            onSnapshot?(updated)
        } catch {
            // The host can accept a new session before the portfolio rejects
            // ambiguous tasks, projects or questions. Keep a stale graph only
            // within its own session. Invalidate the cache too, so returning
            // to the exact previous input rebuilds a usable projection.
            if let previous = projected, !previous.sharesGraph(with: input) {
                projected = nil
                snapshot = nil
                counts = nil
            }
            if projectionError == nil {
                projectionError = "Couldn’t verify the workspace overview. Reconnect before acting."
            }
        }
    }

    func refresh() async { await host?.refresh() }

    func readArtifact(_ artifact: PortfolioArtifact) async throws -> String {
        guard case .text(let text) = try await artifactPreview(artifact) else { throw PortfolioError.artifactIsBinary }
        return text
    }

    func artifactPreview(_ artifact: PortfolioArtifact) async throws -> ArtifactPreview {
        guard snapshot?.artifacts.contains(artifact) == true else { throw PortfolioError.artifactUnavailable }
        guard let host else {
            guard let route = artifact.route, let text = PortfolioSnapshot.previewArtifactText[route] else {
                throw PortfolioError.artifactUnavailable
            }
            return .text(text)
        }
        if let item = artifact.chatImage {
            guard host.currentChatImage(item)?.image.saved == true else { throw PortfolioError.artifactUnavailable }
            let original = try await host.chatImageOriginal(item)
            guard snapshot?.artifacts.contains(artifact) == true else { throw PortfolioError.artifactUnavailable }
            return .image(original.pixels)
        }
        guard let target = artifact.nativeTarget, let source = artifact.evidenceTarget,
              let id = artifact.evidenceID, let current = host.snapshot,
              current.evidence.contains(where: { $0.id == id && $0.target == source && $0.verified }) else {
            throw PortfolioError.artifactUnavailable
        }
        let result: EvidenceContent = try await host.request("read_evidence", EvidenceRead(target: target, evidenceID: id))
        guard result.evidenceID == id, snapshot?.artifacts.contains(artifact) == true else {
            throw PortfolioError.artifactUnavailable
        }
        guard !result.truncated, result.text.utf8.count <= 524_288 else { throw PortfolioError.responseTooLarge }
        return .text(result.text)
    }
}
