import Darwin
import Foundation
import ImageIO
import Testing
@testable import Multplx

@MainActor struct FilePreviewAccessTests {
    private struct Fixture {
        let root: URL
        var home: URL { root.appending(path: "Workspace", directoryHint: .isDirectory) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }

        func write(_ name: String, text: String) throws -> URL {
            let url = root.appending(path: name, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func expectFailure(_ request: FilePreviewRequest, _ reason: FilePreviewFailure, store: PortfolioStore) async {
        guard case .failure(let actual) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Unexpected preview for \(request.displayName)")
            return
        }
        #expect(actual == reason)
        #expect(!actual.title.isEmpty)
        #expect(!actual.localizedDescription.contains("/"))
    }

    @Test func resolvesClickedPathsOnceAndKeepsLabelsShort() {
        for target in ["file:///tmp/Two%20Words.MD", "File://localhost/tmp/Two Words.MD", "/tmp/Two Words.MD",
                       #"sandbox:/tmp/Two\ Words.MD"#, "<file:/tmp/Two%20Words.MD>", "~/Two Words.MD"] {
            let request = FilePreviewRequest(target: target)
            #expect(request.displayName == "Two Words.MD")
            #expect(request.fileExtension == "md")
            let directory = target.hasPrefix("~") ? FileManager.default.homeDirectoryForCurrentUser.path : "/tmp"
            #expect(request.path == directory + "/Two Words.MD")
            #expect(request.baseDirectory == directory)
            #expect(!request.needsBaseDirectory)
        }
        let relative = "./Design%20%28Draft%29/80%25%20%23%3F%2520.md#section%202"
        #expect(FilePreviewRequest(target: relative).needsBaseDirectory)
        let resolved = FilePreviewRequest(target: relative, baseDirectory: "/tmp/100%/checkout")
        #expect(resolved.path == "/tmp/100%/checkout/Design (Draft)/80% #?%20.md")
        #expect(resolved.fragment == "section 2")
        #expect(resolved.id == resolved)
        #expect(FilePreviewRequest(target: "/tmp/100% ready.md").path == "/tmp/100% ready.md")
        for suffix in [":25:4", ":25", "#L25-L27", "#L25C4"] {
            let file = FilePreviewRequest(target: "/tmp/Sources/App.swift" + suffix)
            #expect(file.line == 25)
            #expect(file.path == "/tmp/Sources/App.swift")
        }
        for target in ["", "#", "https://example.invalid/a.md", "file://server/home/data.txt", "//server/a",
                       "file:////server/name", "file://user@localhost/secret", "javascript:alert(1)", "data:text/plain,hello",
                       "sandbox://server/a.txt", "tel:123", "file:///tmp/%ZZ", "x%2Fy.md", "x%5Cy", "%00/a",
                       "a\u{0}b", "%2E%2e/file", "../out",
                       "/tmp/a/../b", "/tmp/a?redirect=true", "/artifact/data/a/%2e%2e/file", "\\server\\file"] {
            let request = FilePreviewRequest(target: target, baseDirectory: "/tmp/checkout")
            #expect(request.path == nil, "Accepted \(target)")
            #expect(!request.needsBaseDirectory)
        }
        #expect(FilePreviewRequest(target: "file.md", baseDirectory: "../checkout").path == nil)
    }

    @Test func localFilesUseTheSuppliedCheckoutAndExplicitOutsidePaths() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = PortfolioStore(preview: true)
        let markdown = try fixture.write("My checkout/a #?.md", text: "# Right checkout")
        _ = try fixture.write("other/a #?.md", text: "# Wrong checkout")
        let relative = FilePreviewRequest(target: "./a%20%23%3F.md", baseDirectory: markdown.deletingLastPathComponent().path)
        for file in [relative, FilePreviewRequest(target: markdown.absoluteString)] {
            guard case .markdown(let text) = await FilePreviewLoader.load(file, store: store) else {
                Issue.record("Missing Markdown")
                return
            }
            #expect(text == "# Right checkout")
        }
        let html = try fixture.write("Outside/a report.html", text: "<h1>Generated report</h1>")
        guard case .html(let source) = await FilePreviewLoader.load(.init(target: html.path), store: store) else {
            Issue.record("Missing standalone HTML")
            return
        }
        #expect(source == "<h1>Generated report</h1>")
        #expect(try String(contentsOf: html, encoding: .utf8) == source)
        let vector = try fixture.write("Outside/diagram.svg", text: "<svg><rect/></svg>")
        guard case .html(let markup) = await FilePreviewLoader.load(.init(target: vector.path), store: store) else {
            Issue.record("Missing static SVG")
            return
        }
        #expect(markup == "<svg><rect/></svg>")
        await expectFailure(.init(target: "a.md"), .relative, store: store)
        for (name, text) in [("empty.txt", ""), ("README", "Plain text"), ("report.json", "{\"count\":2}"),
                             (".codex/visualizations/view.txt", "Agent output"), ("Auth.swift", "struct Auth {}"),
                             (".multplx-worktrees-fixture/checkout/report.txt", "Worktree output"),
                             ("source.swift", "let x = 42"), ("big.md", String(repeating: "a", count: 128 * 1024 + 1))] {
            let url = try fixture.write(name, text: text)
            guard case .text(let actual) = await FilePreviewLoader.load(.init(target: url.path), store: store) else {
                Issue.record("Missing text for \(name)")
                continue
            }
            #expect(actual == text)
        }
    }

    @Test func checkoutAuthorityDoesNotTravelToSiblings() {
        let path = "/opt/repositories/.multplx-worktrees-example/current"
        let work = ProjectWorkSnapshot(directory: URL(filePath: path, directoryHint: .isDirectory), path: path,
                                       summary: "", truncated: false)
        let report = FilePreviewRequest(target: "results/output.md", worktree: work)
        #expect(report.path == path + "/results/output.md")
        #expect(report.verifiedCheckout == path)
        #expect(report.child("next.html").verifiedCheckout == path)
        #expect(report.child("nested/next.md").path == path + "/results/nested/next.md")
        #expect(report.child(path + "-other/secret.txt").verifiedCheckout == nil)
        #expect(report.child("file:///opt/other-project/plan.md").verifiedCheckout == nil)
        #expect(report.child("../../../other-project/plan.md").path == nil)
        #expect(FilePreviewRequest(target: "results/output.md", baseDirectory: path).verifiedCheckout == nil)
    }

    @Test func missingFoldersNamedPipesLinksAndSecretsStayClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = PortfolioStore(preview: true)
        let file = try fixture.write("source.txt", text: "Do not read through links")
        let fifo = fixture.root.appending(path: "pipe")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let link = fixture.root.appending(path: "redirect")
        let folder = fixture.root.appending(path: "folder")
        let hard = fixture.root.appending(path: "hard")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: fixture.root)
        try FileManager.default.linkItem(at: file, to: hard)
        for url in [fifo, link, folder.appending(path: "source.txt"), hard] {
            await expectFailure(.init(target: url.path), .restricted, store: store)
        }
        for name in [".env", ".env.local", ".ssh/config", ".config/key", ".git/config", "id_rsa",
                     "auth.json", "credentials.yml", "private.PEM", "key.p12", ".codex/private.txt"] {
            let url = try fixture.write(name, text: "Never disclose this value")
            await expectFailure(.init(target: url.path), .restricted, store: store)
        }
        await expectFailure(.init(target: fixture.root.path), .directory, store: store)
        await expectFailure(.init(target: fixture.root.path + "/missing.txt"), .missing, store: store)
        await expectFailure(.init(target: "file://remote/tmp/notes.md"), .restricted, store: store)
    }

    @Test func boundsReadsAndDistinguishesMediaFromBinary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = PortfolioStore(preview: true)
        let file = try fixture.write("bytes.bin", text: "abc\u{0}def")
        let request = FilePreviewRequest(target: file.path)
        await expectFailure(request, .unsupported, store: store)
        try Data([0xff, 0xab, 0xfe]).write(to: file)
        await expectFailure(request, .unsupported, store: store)
        try Data([0xff, 0xfe, 65, 0, 66, 0]).write(to: file)
        guard case .text("AB") = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing UTF-16 text")
            return
        }
        let data = Data("%PDF-1.4\n".utf8)
        try data.write(to: file)
        guard case .pdf(let pdf) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing PDF")
            return
        }
        #expect(pdf == data)
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: file)
        guard case .image(let image) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing raster image")
            return
        }
        #expect(image.width == 1 && image.height == 1)
        try Data(repeating: 32, count: 2 * 1024 * 1024 + 1).write(to: file)
        await expectFailure(request, .tooLarge, store: store)
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try writer.close()
        await expectFailure(request, .tooLarge, store: store)
    }

    @Test func catalogRequiresVerifiedEvidenceAndNeverFallsBackToDisk() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let peer = NativePortfolioPeer(source: "<p>From host</p>")
        let store = PortfolioStore(host: NativeHostStore(home: fixture.home, transport: peer))
        await store.refresh()
        let file = try #require(store.snapshot?.artifacts.first)
        let request = FilePreviewRequest(artifact: file)
        #expect(request.artifact == file)
        #expect(request.baseDirectory == nil)
        guard case .html(let text) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing verified evidence")
            return
        }
        #expect(text == "<p>From host</p>")
        let local = try fixture.write("private.md", text: "Unverified file")
        let forged = PortfolioArtifact(title: "Forged", kind: "brief", sourcePath: local.path, route: nil)
        await expectFailure(.init(artifact: forged), .artifact, store: store)
        #expect(await peer.calls == ["hello", "read_evidence"])
        let sample = PortfolioStore(preview: true)
        let route = "/artifact/data/checkout/brief.md"
        guard case .markdown(let source) = await FilePreviewLoader.load(.init(target: route), store: sample) else {
            Issue.record("Missing catalog route")
            return
        }
        #expect(source == PortfolioSnapshot.previewArtifactText[route])
        await expectFailure(.init(target: "/artifact/data/unknown.md"), .artifact, store: sample)
    }

    @Test func attachmentCopiesAreValidatedAndHandlesRemainOpaque() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = PortfolioStore(host: NativeHostStore(home: fixture.home, transport: NativePortfolioPeer()))
        await store.refresh()
        let files = ChatAttachmentStore(home: fixture.home)
        let url = try fixture.write("draft.txt", text: "Original")
        let file = try files.importAttachment(.file(url))
        let request = FilePreviewRequest(attachment: file)
        #expect(request.path == nil && request.baseDirectory == nil)
        #expect(request.attachment == file)
        try Data("Updated".utf8).write(to: url)
        guard case .text(let text) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing staged attachment")
            return
        }
        #expect(text == "Original")
        let staged = try #require(file.url)
        await expectFailure(.init(target: staged.path), .restricted, store: store)
        await expectFailure(.init(attachment: ChatAttachment(reference: url.path)), .attachment, store: store)
        let forged = ChatAttachment(id: file.id, name: file.name, url: url, isImage: false, byteCount: 7)
        await expectFailure(.init(attachment: forged), .attachment, store: store)
        try Data("Changed size".utf8).write(to: #require(file.url))
        await expectFailure(request, .attachment, store: store)
    }

    @Test func receiptTitlesCannotHideChecksOrLimitationsInMarkup() async throws {
        struct ReceiptPeer: NativeHostTransport {
            let chat: ChatPeer
            let receipt: String

            func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
                let payload = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
                guard payload["op"] as? String == "read_evidence" else {
                    return try await chat.exchange(request, id: id, observe: observe)
                }
                let evidence = try #require(payload["evidence_id"] as? String)
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "id": id, "type": "artifact", "evidence_id": evidence, "text": receipt, "truncated": false
                ])
            }
        }
        let fixture = try Fixture()
        defer { fixture.remove() }
        let main = ChatFixture.agent()
        var snapshot = ChatFixture.projection([main])
        snapshot.evidence = ["Report.html", "Output.md"].map {
            NativeEvidence(id: $0, summary: $0, path: nil, verified: true, target: main.target)
        }
        let receipt = "Summary: <style>body{display:none}</style>\nChecks: failed\nLimitations: incomplete"
        let peer = ReceiptPeer(chat: ChatPeer(snapshot), receipt: receipt)
        let store = PortfolioStore(host: NativeHostStore(home: fixture.home, transport: peer))
        await store.refresh()
        let files = try #require(store.snapshot?.artifacts)
        #expect(files.count == 2)
        for file in files {
            let request = FilePreviewRequest(artifact: file)
            #expect(request.isReceipt && request.fileExtension.isEmpty)
            guard case .text(let text) = await FilePreviewLoader.load(request, store: store) else {
                Issue.record("Receipt was treated as a document")
                continue
            }
            #expect(text == receipt)
        }
    }

    @Test func scratchDirectoriesUseTheConversationLeaseAcrossHandoff() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var main = ChatFixture.agent()
        main.projectID = "selected"
        var snapshot = ChatFixture.projection([main, ChatFixture.agent("worker-1")])
        snapshot.projects = [NativeProject(id: "selected", name: "Selected", path: fixture.root.appending(path: "project").path)]
        let store = PortfolioStore(host: NativeHostStore(home: fixture.home, transport: ChatPeer(snapshot)))
        await store.refresh()
        let initial = try #require(store.snapshot?.primary?.nativeTarget)
        let worker = try #require(store.snapshot?.tasks.first?.nativeTarget)
        let additional = NativeTarget(homeID: initial.homeID, ownerID: initial.ownerID, epoch: initial.epoch,
                                      conversationID: "session-" + String(repeating: "0", count: 64), taskID: "main",
                                      attemptID: "other", generation: 1, revision: 1, executionID: "new", sessionID: nil, turnID: nil)
        let handedOff = NativeTarget(homeID: worker.homeID, ownerID: worker.ownerID, epoch: worker.epoch,
                                     conversationID: worker.conversationID, taskID: worker.taskID, attemptID: worker.attemptID,
                                     generation: worker.generation, revision: worker.revision,
                                     executionID: "new", sessionID: "different", turnID: nil)
        func directory(_ target: NativeTarget) -> String {
            FilePreviewRequest.scratchDirectory(for: target, home: fixture.home)
        }
        #expect(directory(initial).hasSuffix("/artifacts/scratch/0d6e4079e36703ebd37c00722f5891d28b0e2811dc114b129215123adcce3605"))
        #expect(directory(worker).hasSuffix("/artifacts/scratch/13029f9e83d15b3d437c2a7568fc1ca7990ecf3ff79bef6da08f13ff5ae12af8"))
        #expect(directory(additional).hasSuffix("/artifacts/scratch/c284340e3e6e2308a4dba2f3e331f12bb5a8eba8e22fa2dab62665234c9820ae"))
        #expect(directory(worker) == directory(handedOff))
        for target in [initial, worker, additional] {
            let folder = URL(filePath: directory(target), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(target.taskID.utf8).write(to: folder.appending(path: "result.txt"))
            let request = FilePreviewRequest(target: "result.txt", baseDirectory: directory(target))
            if target == additional {
                await expectFailure(request, .restricted, store: store)
            } else if case .text(let text) = await FilePreviewLoader.load(request, store: store) {
                #expect(text == target.taskID)
            } else { Issue.record("Missing conversation file") }
        }
        let privateFile = try fixture.write("Workspace/artifacts/providers/other.toml", text: "Private")
        await expectFailure(.init(target: privateFile.path), .restricted, store: store)
    }

    @Test func inlineVisualsKeepOriginalSourceAndNoPath() async {
        let store = PortfolioStore(preview: true)
        let html = "<html><svg></svg></html>"
        let request = FilePreviewRequest(inlineHTML: html, name: "Diagram.svg", source: "graph LR")
        #expect(request.inlineHTML == html && request.inlineSource == "graph LR")
        #expect(request.path == nil && request.baseDirectory == nil)
        #expect(request.displayName == "Diagram.svg")
        guard case .html(let content) = await FilePreviewLoader.load(request, store: store) else {
            Issue.record("Missing inline preview")
            return
        }
        #expect(content == html)
        let large = String(repeating: "A", count: 2 * 1024 * 1024 + 1)
        await expectFailure(.init(inlineHTML: large), .tooLarge, store: store)
        await expectFailure(.init(inlineHTML: html, source: large), .tooLarge, store: store)
    }
}
