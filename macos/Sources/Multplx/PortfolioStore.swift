import Foundation
import Observation

// Viz normally serves the previous cache entry while it collects the next
// snapshot. Keep stale data ineligible for sends immediately, but avoid a
// warning flash during a healthy revalidation. Never defer a failed refresh.
struct PortfolioFreshnessWarning {
    private var started: ContinuousClock.Instant?

    mutating func update(_ poll: PortfolioPoll, now: ContinuousClock.Instant = .now) -> Bool {
        guard poll.isStale else {
            started = nil
            return poll.error != nil
        }
        guard poll.error == nil, poll.revalidating, let age = poll.observationAge, age < 10 else { return true }
        let since = started ?? now
        started = since
        return since.duration(to: now) >= .seconds(4)
    }
}

@MainActor
@Observable final class PortfolioStore {
    private(set) var snapshot: PortfolioSnapshot?
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var isStale = false
    private(set) var showsStaleWarning = false
    @ObservationIgnored private var freshnessWarning = PortfolioFreshnessWarning()
    private(set) var observationAge: TimeInterval?
    @ObservationIgnored var onSnapshot: ((PortfolioSnapshot) -> Void)?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var isRunning = false
    private let client: PortfolioClient?

    init(preview: Bool = false, client: PortfolioClient? = nil) {
        self.client = preview ? nil : (client ?? PortfolioClient())
        snapshot = preview ? .preview : nil
    }

    func refresh() async {
        guard client != nil else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        repeat {
            await pollOnce()
            guard isStale, error == nil, clock.now < deadline, !Task.isCancelled else { return }
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
        } while !Task.isCancelled
    }

    func run() async {
        guard client != nil, !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        while !Task.isCancelled {
            await pollOnce()
            let delay: Duration = if error != nil { .seconds(5) }
                else if isStale { .milliseconds(500) }
                else { .milliseconds(2_500) }
            do { try await Task.sleep(for: delay) }
            catch { return }
        }
    }

    func readArtifact(_ artifact: PortfolioArtifact) async throws -> String {
        guard case .text(let text) = try await artifactPreview(artifact) else { throw PortfolioError.artifactIsBinary }
        return text
    }

    func artifactPreview(_ artifact: PortfolioArtifact) async throws -> ArtifactPreview {
        if let client {
            return try await client.artifactPreview(artifact)
        }
        guard let route = artifact.route, let text = PortfolioSnapshot.previewArtifactText[route] else {
            throw PortfolioError.artifactUnavailable
        }
        return .text(text)
    }

    private func pollOnce() async {
        if let inFlight {
            await inFlight.value
            return
        }
        guard let client, !Task.isCancelled else { return }
        isLoading = snapshot == nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                isLoading = false
                inFlight = nil
            }
            do {
                let result = try await client.poll()
                guard !Task.isCancelled else { return }
                error = result.error
                let warning = freshnessWarning.update(result)
                showsStaleWarning = warning || (result.isStale && (showsStaleWarning || snapshot == nil))
                isStale = result.isStale
                observationAge = result.observationAge
                if let updated = result.snapshot {
                    snapshot = updated
                    onSnapshot?(updated)
                }
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
                isStale = snapshot != nil
                showsStaleWarning = isStale
            }
        }
        inFlight = task
        await task.value
    }
}
