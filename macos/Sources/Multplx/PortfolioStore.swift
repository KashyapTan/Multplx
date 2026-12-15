import Foundation
import Observation

// A view of the same host snapshot used by Chat. Do not create a second
// writer, launcher, broadcaster, polling loop or independent source of truth.
@MainActor
@Observable final class PortfolioStore {
    private(set) var snapshot: PortfolioSnapshot?
    private var projectionError: String?
    private let host: NativeHostStore?
    @ObservationIgnored var onSnapshot: ((PortfolioSnapshot) -> Void)?

    var error: String? { projectionError ?? host?.problem?.message }
    var isStale: Bool { projectionError != nil || host?.isReady == false }
    var hasLiveProjection: Bool { projectionError == nil && host?.hasLiveSnapshot != false }
    var showsStaleWarning: Bool { !hasLiveProjection && snapshot != nil }
    var observationAge: TimeInterval? { snapshot?.generatedAt.map { max(0, -$0.timeIntervalSinceNow) } }

    init(preview: Bool = false, host: NativeHostStore? = nil) {
        self.host = preview ? nil : host
        snapshot = preview ? .preview : nil
        self.host?.addObserver { [weak self] current in self?.apply(current) }
    }

    private func apply(_ current: NativeHostSnapshot) {
        guard let host else { return }
        do {
            var updated = try PortfolioSnapshot(native: current, home: host.home)
            let ids = updated.tasks.map(\.id) + updated.nativeChildren.map(\.id)
            updated.orbitIndices = OrbitDeck.assign(ids, home: updated.home, defaults: .standard)
            projectionError = nil
            snapshot = updated
            onSnapshot?(updated)
        } catch {
            projectionError = "Couldn’t verify the workspace overview. Reconnect before acting."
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
