import CryptoKit
import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct OrbitCatalogTests {
    @Test func packagedViewsAreUniqueTransparentAndAvailableAtBothScales() throws {
        #expect(OrbitCatalog.name(index: 0) == "Black hole")
        #expect(OrbitCatalog.name(index: 25) == "Heavy lifter")
        #expect(Set(OrbitCatalog.names).count == 65)
        #expect(OrbitCatalog.angles.count == 7)
        var hashes = Set<SHA256.Digest>()
        for large in [false, true] {
            for index in OrbitCatalog.names.indices {
                for angle in OrbitCatalog.views(for: index) {
                    try autoreleasepool {
                        let image = try #require(OrbitCatalog.image(index: index, angle: angle, large: large))
                        let expected = large ? (angle == 0 ? 400 : 320) : 96
                        #expect(!image.isTemplate)
                        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                        #expect(cg.width == expected)
                        #expect(cg.height == expected)
                        #expect(cg.alphaInfo != .none)
                        let pixels = try #require(cg.dataProvider?.data)
                        hashes.insert(SHA256.hash(data: pixels as Data))
                    }
                }
            }
        }
        #expect(hashes.count == 2 * (1 + 64 * 7))
        #expect(OrbitCatalog.views(for: 0) == 0...0)
        #expect(OrbitCatalog.views(for: 1) == -3...3)
        let stationary = try #require(OrbitCatalog.image(index: 0))
        #expect(OrbitCatalog.image(index: 0, angle: 3) === stationary)
    }

    @Test func graphReusesTheOpticalSizeAtEachDisplayScale() throws {
        let weighted = try #require(OrbitCatalog.horizon)
        let detail = try #require(OrbitCatalog.horizonLarge)
        let medium = try #require(OrbitCatalog.horizonImage(radius: 31, pixelScale: 1))
        #expect(medium !== weighted)
        #expect(OrbitCatalog.horizonImage(radius: 78.4, pixelScale: 2) === medium)
        #expect(OrbitCatalog.horizonImage(radius: 30, pixelScale: 3) === weighted)
        #expect(OrbitCatalog.horizonImage(radius: 80, pixelScale: 2) === medium)
        #expect(OrbitCatalog.horizonImage(radius: 81, pixelScale: 2) === detail)
        #expect(OrbitCatalog.horizonImage(radius: 0, pixelScale: 2) == nil)
        #expect(OrbitCatalog.horizonImage(radius: 5, pixelScale: -1) == nil)
        #expect(OrbitCatalog.horizonImage(radius: .infinity, pixelScale: 1) == nil)
        #expect(OrbitCatalog.horizonImage(radius: 19.5, pixelScale: .nan) == nil)
    }

    @Test func graphHorizonHasBothOpticalSizesAndAClearMargin() throws {
        let cases: [(CGFloat, CGFloat, Int)] = [
            (19.5, 1, 156), (20, 1, 156), (21, 1, 312),
            (19.5, 2, 312), (20, 2, 312), (21, 2, 624),
            (30, 2, 624), (30, 3, 1200), (31, 1, 1280), (78.4, 2, 1280), (81, 2, 2400),
        ]
        var seen = Set<ObjectIdentifier>()
        for (radius, scale, width) in cases {
            let source = try #require(OrbitCatalog.horizonImage(radius: radius, pixelScale: scale))
            #expect(OrbitCatalog.horizonImage(radius: radius, pixelScale: scale) === source)
            seen.insert(ObjectIdentifier(source))
            let cg = try #require(source.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(cg.width == width)
            #expect(cg.height == width / 2)
            #expect(!source.isTemplate)
            let pixels = NSBitmapImageRep(cgImage: cg)
            let core = try #require(pixels.colorAt(x: cg.width / 2, y: cg.height / 2))
            let corner = try #require(pixels.colorAt(x: 0, y: 0))
            #expect(core.alphaComponent > 0.99)
            #expect(corner.alphaComponent < 0.01)
        }
        #expect(seen.count == 6)
    }

    @Test func invalidRequestsRecoverWithoutSubstitutingTheOrchestrator() throws {
        #expect(OrbitCatalog.name(index: -1) == "Agent")
        #expect(OrbitCatalog.image(index: -1) == nil)
        #expect(OrbitCatalog.image(index: 65) == nil)
        #expect(OrbitCatalog.image(index: 0, angle: .max) == nil)
        #expect(OrbitCatalog.image(index: 64, angle: .min) == nil)
        let thumbnail = try #require(OrbitCatalog.image(index: 64))
        #expect(OrbitCatalog.image(index: 64) === thumbnail)
        #expect(OrbitCatalog.image(index: 64, large: true) !== thumbnail)

        for index in [-1, 0, 28, 64] {
            let renderer = ImageRenderer(content: OrbitAvatar(index: index, size: 22))
            renderer.scale = 2
            let rendered = try #require(renderer.cgImage)
            #expect(rendered.width == 44)
            #expect(rendered.height == 44)
        }
    }

    @Test func shuffledDeckDealsAllWorkersBeforeRepeating() throws {
        let ids = (1...129).map { "work-\($0)" }
        let first = OrbitDeck.assign(ids + [ids[0], GraphModel.rootID], home: "/fixture")
        #expect(first.count == 130)
        #expect(first[GraphModel.rootID] == 0)
        for chunk in [ids[0..<64], ids[64..<128]] {
            let models = chunk.compactMap { first[$0] }
            #expect(Set(models) == Set(1...64))
            #expect(models != Array(1...64))
        }
        #expect(OrbitDeck.assign(ids, home: "/fixture") == first)
        #expect(OrbitDeck.assign(ids, home: "/other") != first)
        #expect(OrbitDeck.assign([], home: "/empty") == [GraphModel.rootID: 0])
    }

    @Test func reorderingAddingAndReplacingAgentsRetainsAssignments() throws {
        let suite = "test.orbit." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let home = "/synthetic/fixture"
        let ids = (0..<64).map { "conversation-\($0)" }
        let workers = Array(ids.prefix(21))
        let first = OrbitDeck.assign(workers, home: home, defaults: defaults)
        let all = OrbitDeck.assign(ids, home: home, defaults: defaults)
        for id in workers { #expect(first[id] == all[id]) }
        let restored = try #require(UserDefaults(suiteName: suite))
        #expect(OrbitDeck.assign(ids.reversed(), home: home, defaults: restored) == all)
        let changed = OrbitDeck.assign(["new"] + ids.dropFirst(), home: home, defaults: restored)
        for id in ids.dropFirst() { #expect(all[id] == changed[id]) }
        #expect(changed["new"] == all[ids[0]])
        let saved = try #require(defaults.persistentDomain(forName: suite))
        #expect(!saved.description.contains(home))
        #expect(!saved.description.contains("conversation-"))
        let key = try #require(saved.keys.first)
        defaults.set(["unknown", "unknown"], forKey: key)
        let repaired = OrbitDeck.assign(ids, home: home, defaults: defaults)
        #expect(Set(repaired.values) == Set(0...64))
        #expect(defaults.stringArray(forKey: key)?.count == 64)
    }

    @Test func projectionUsesTheSharedIdentityMap() throws {
        var snapshot = PortfolioSnapshot.preview
        let initial = GraphModel(snapshot)
        #expect(initial.orbitIndex(for: GraphModel.rootID) == 0)
        #expect(initial.orbitIndex(for: "missing") == -1)
        let id = try #require(initial.nodes.first(where: { !$0.isRoot })?.id)
        #expect(initial.orbitIndex(for: id) > 0)
        var mapping = initial.orbitIndices
        mapping[id] = 64
        snapshot.orbitIndices = mapping
        #expect(GraphModel(snapshot).orbitIndex(for: id) == 64)
    }

    @Test func projectionStepsClampAndGalleryNavigationResetsThePose() {
        var pose = OrbitPose(index: -1, showsGrid: true)
        #expect(pose.index == 0)
        pose.show(-1)
        #expect(!pose.showsGrid && pose.index == 64)
        pose.drag(17)
        #expect(pose.angle == 1)
        pose.drag(34)
        #expect(pose.angle == 2)
        pose.endDrag()
        pose.drag(80)
        #expect(pose.angle == 3)
        pose.turn(to: -4)
        #expect(pose.angle == -3)
        pose.show(65)
        #expect(pose.index == 0 && pose.angle == 0)
        pose.drag(-17)
        #expect(pose.angle == 0)
        pose.show(1)
        pose.drag(-17)
        #expect(pose.angle == -1)
    }

    @Test func readOnlyAvatarInspectsOnlyTheSelectedIdentity() async throws {
        let model = GraphModel(.preview)
        let root = try #require(model.byID[GraphModel.rootID])
        #expect(root.hostAgent == nil)
        let selection = GraphAgentSelection(node: root)
        func modal(current: GraphNode?) -> AgentModal {
            AgentModal(selection: selection, current: current, model: model, snapshot: .preview,
                       readOnly: true, stale: false, submissions: GraphAnswerSubmissions(),
                       send: { _, _, _ in Issue.record("Unexpected message") },
                       answer: { _, _ in Issue.record("Unexpected answer") },
                       focus: { Issue.record("Unexpected navigation") }, openTask: nil)
        }
        let fallback = modal(current: root)
        #expect(fallback.avatarIndex == 0)
        #expect(modal(current: nil).avatarIndex == -1)

        // Keep the inspection action local, without opening a popover on the user's screen.
        var inspected: Int?
        let view = HostedView(fallback.avatar { inspected = fallback.avatarIndex }, width: 44, height: 44)
        defer { view.close() }
        try view.click(CGPoint(x: 22, y: 22))
        try await view.wait(for: "read-only black hole inspection") { inspected == 0 }
        #expect(!selection.hasDraft)
    }

    @Test func readOnlyAvatarRejectsReplacementWithoutALiveWorkspace() throws {
        let snapshot = try AgentFixture.portfolio()
        let model = GraphModel(snapshot)
        let key = PortfolioTask.key(for: AgentFixture.target("leaf"))
        let selected = try #require(model.byID[key])
        let replacement = try #require(GraphModel(try AgentFixture.portfolio(generation: 2)).byID[key])
        let selection = GraphAgentSelection(node: selected)
        // No host, chat controller, or environment is installed for this read.
        func avatar(_ current: GraphNode) -> Int {
            AgentModal(selection: selection, current: current, model: model, snapshot: snapshot,
                       readOnly: true, stale: true, submissions: GraphAnswerSubmissions(),
                       send: { _, _, _ in Issue.record("Unexpected message") },
                       answer: { _, _ in Issue.record("Unexpected answer") },
                       focus: { Issue.record("Unexpected navigation") }, openTask: nil).avatarIndex
        }
        #expect(avatar(selected) == model.orbitIndex(for: key))
        #expect(avatar(replacement) == -1)
    }

    @Test func galleryMountsTheModelAndTheChooser() throws {
        let graph = GraphModel(.preview)
        for (index, showsGrid) in [(0, false), (1, false), (1, true)] {
            let gallery = OrbitGallery(index: index, model: graph, showsGrid: showsGrid)
            let host = NSHostingView(rootView: gallery)
            let size = host.fittingSize
            #expect(size.width == 362)
            #expect(size.height == 382)
        }
    }
}
