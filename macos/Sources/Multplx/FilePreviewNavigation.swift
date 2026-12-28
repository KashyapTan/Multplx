import ScrollChrome
import SwiftUI

/// The reader belongs to the window, not to an individual message or tab.
@MainActor @Observable final class FilePreviewNavigation {
    struct Page: Identifiable {
        let id = UUID()
        let request: FilePreviewRequest
        let relativeLink: (href: String, agent: NativeTarget)?
        var failed = false
    }

    struct ExpandedContent {
        let id: UUID
        let view: AnyView
    }

    private var history: [Page] = []
    private(set) var expanded: ExpandedContent?
    @ObservationIgnored let focus = WorkspaceOverlayFocus()
    var current: Page? { history.last }
    var isPresented: Bool { current != nil || expanded != nil }
    var canGoBack: Bool { history.count > 1 }

    /// A gallery already owns its approved media. Reuse the window and
    /// modal lifetime without converting that media to a filesystem URL.
    func present<Detail: View>(@ViewBuilder _ detail: @MainActor (@escaping () -> Void) -> Detail) {
        guard !isPresented else { return }
        focus.remember()
        let id = UUID()
        let view = detail { [weak self] in
            if self?.expanded?.id == id { self?.close() }
        }
        expanded = ExpandedContent(id: id, view: AnyView(view))
    }

    func open(_ request: FilePreviewRequest) {
        if let image = request.artifact?.chatImage {
            present { close in MediaViewer(items: [image], selectedID: image.id, close: close) }
            return
        }
        push(Page(request: request, relativeLink: nil))
    }

    func open(_ file: PortfolioArtifact, in snapshot: PortfolioSnapshot) {
        // Legacy task pointers can give the same catalog entry a role
        // like “Accepted brief” instead of its filename. Always submit
        // the catalog object itself to the store for verification.
        if file.nativeTarget == nil, let route = file.route,
           let entry = snapshot.artifacts.first(where: {
               $0.nativeTarget == nil && $0.route == route && $0.sourcePath == file.sourcePath
           }) {
            open(FilePreviewRequest(artifact: entry))
        } else {
            open(FilePreviewRequest(artifact: file))
        }
    }

    func open(href: String, agent: NativeTarget? = nil, from document: FilePreviewRequest? = nil) {
        let request = document?.child(href) ?? FilePreviewRequest(target: href)
        // A historical receipt must never resolve against the workspace
        // that happens to be assigned to its successor today.
        let receipt = document?.artifact
        let origin = receipt?.evidenceTarget
        let current = receipt?.nativeTarget
        let owner = current.flatMap { origin?.belongsToAssignment($0) == true ? $0 : nil }
        if request.needsBaseDirectory, let agent = agent ?? owner {
            push(Page(request: request, relativeLink: (href, agent)))
        } else {
            open(request)
        }
    }

    private func push(_ page: Page) {
        guard expanded == nil else { return }
        if !isPresented { focus.remember() }
        if history.count == 32 { history.removeFirst() }
        history.append(page)
    }

    /// A checkout is verified only when a relative link is clicked. The
    /// registered project folder can point to a different branch entirely.
    func resolve(_ page: Page, host: NativeHostStore?) async {
        guard let link = page.relativeLink, current?.id == page.id else { return }
        var request: FilePreviewRequest?
        if let host, host.hasLiveSnapshot, let snapshot = host.snapshot,
           snapshot.ownerID == link.agent.ownerID,
           let agent = snapshot.agents.first(where: { $0.target == link.agent }) {
            // Selecting a project on main changes the default for new
            // assignments. Main's own working directory is still scratch.
            if agent.target.taskID == "main" || agent.projectID == nil {
                let base = FilePreviewRequest.scratchDirectory(for: agent.target, home: host.home)
                request = FilePreviewRequest(target: link.href, baseDirectory: base)
            } else if let work = try? await ProjectWorkSnapshot.read(agent.target, host: host) {
                request = FilePreviewRequest(target: link.href, worktree: work)
            }
        }
        // A late response must never reopen a closed or superseded preview.
        guard !Task.isCancelled, current?.id == page.id else { return }
        guard let request else {
            history[history.count - 1].failed = true
            return
        }
        history[history.count - 1] = Page(request: request, relativeLink: nil)
    }

    func retry(_ page: Page) {
        guard current?.id == page.id, page.failed else { return }
        history[history.count - 1] = Page(request: page.request, relativeLink: page.relativeLink)
    }

    func back() {
        if canGoBack { history.removeLast() }
    }

    func close() {
        guard isPresented else { return }
        history.removeAll()
        expanded = nil
    }

    /// Native sheets float above all SwiftUI overlays. Suspend their
    /// presentation while keeping the owning selection and draft in place.
    func suspending(_ sheet: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { !self.isPresented && sheet.wrappedValue }, set: {
            if !self.isPresented { sheet.wrappedValue = $0 }
        })
    }
}

extension View {
    func filePreviewLayer(_ previews: FilePreviewNavigation, store: PortfolioStore,
                          host: NativeHostStore?, scale: CGFloat) -> some View {
        modifier(FilePreviewLayer(previews: previews, store: store, host: host, scale: scale))
    }

    func filePreviewLinks(for agent: NativeTarget, available: Bool = true) -> some View {
        modifier(FilePreviewLinks(agent: agent, available: available))
    }

    func filePreviewLinks(request: FilePreviewRequest) -> some View {
        ScrollViewReader { reader in
            modifier(FilePreviewLinks(document: request, reader: reader))
                .task(id: request.fragment) {
                    guard let fragment = request.fragment, request.line == nil else { return }
                    await Task.yield()
                    if !Task.isCancelled { reader.scrollTo(MarkdownHeading(fragment), anchor: .top) }
                }
        }
    }
}

struct PreviewSelectionOrigin: PreferenceKey {
    struct Source: Equatable {
        let selection: UUID
        let session: String?
        let assignment: ChatDraftKey
        let provider: String
        let handoff, account, auth: String?

        @MainActor init?(_ workspace: Workspace?) {
            guard let workspace, let selected = workspace.sheet?.agent, selected.workspaceTab == .transcript,
                  let original = selected.node.hostAgent, workspace.host.hasLiveSnapshot,
                  let snapshot = workspace.host.snapshot, let current = workspace.chat.agent(for: original.target)
            else { return nil }
            selection = selected.id
            assignment = ChatDraftKey(current.target)
            session = snapshot.workspaceSessionID
            provider = current.provider
            handoff = current.handoffID
            let info = snapshot.providers.first { $0.id == current.provider }
            account = info?.account
            auth = info?.authSource
        }
    }
    struct Item {
        let page: UUID
        let source: Source
        let ask: (String) -> Void
    }
    static var defaultValue: Item? { nil }
    static func reduce(value: inout Item?, nextValue: () -> Item?) {
        if let next = nextValue() { value = next }
    }
}

private struct FilePreviewLayer: ViewModifier {
    let previews: FilePreviewNavigation
    let store: PortfolioStore
    let host: NativeHostStore?
    let scale: CGFloat
    @Environment(Workspace.self) private var workspace: Workspace?

    func body(content: Content) -> some View {
        content
            .disabled(previews.isPresented)
            .allowsHitTesting(!previews.isPresented)
            // Keep the underlying layers mounted without applying an
            // accessibility modifier to the entire window. An extra AX
            // group here obscures controls in nested SwiftUI scroll views.
            .opacity(previews.isPresented ? 0 : 1)
            .onChange(of: previews.isPresented) { _, presented in
                // Native editors become eligible again only after the
                // disabled environment has been removed.
                if !presented { previews.focus.restore() }
            }
            .overlayPreferenceValue(PreviewSelectionOrigin.self) { origin in
                if previews.isPresented {
                    Group {
                        if let expanded = previews.expanded {
                            expanded.view.id(expanded.id)
                        } else if let page = previews.current {
                            document(page)
                                .id(page.id)
                                .environment(\.askInSideChat, previewAction(origin, page: page))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .workspaceScale(scale)
                    .background(AstraStyle.base.ignoresSafeArea())
                    .background(AstraPresentationFocus().allowsHitTesting(false))
                }
            }
            .environment(previews)
    }

    private func previewAction(_ origin: PreviewSelectionOrigin.Item?,
                               page: FilePreviewNavigation.Page) -> ((String) -> Void)? {
        guard page.request.inlineHTML != nil, let origin, origin.page == page.id else { return nil }
        return { text in
            guard previews.current?.id == origin.page,
                  PreviewSelectionOrigin.Source(workspace) == origin.source else { return }
            previews.close()
            origin.ask(text)
        }
    }

    @ViewBuilder private func document(_ page: FilePreviewNavigation.Page) -> some View {
        if page.relativeLink != nil {
            VStack {
                HStack {
                    if previews.canGoBack {
                        AstraIconButton("Go back", icon: "chevron-left", size: 18, action: previews.back)
                            .frame(width: 36, height: 32)
                            .accessibilityIdentifier("file-preview-back")
                    }
                    Spacer()
                    AstraIconButton("Close preview", icon: "x", size: 18, action: previews.close)
                        .frame(width: 36, height: 32)
                        .accessibilityIdentifier("file-preview-close")
                }.padding()
                Group {
                    if page.failed {
                        FilePreviewError(title: "Folder unavailable",
                                         detail: "Check the connection or reopen this agent to find the file.") {
                            previews.retry(page)
                        }
                    } else {
                        WorkspaceLoading("Opening file…")
                            .task(id: page.id) { await previews.resolve(page, host: host) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(AstraModalAnchor(.overlay, close: previews.close))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("file-preview")
        } else {
            let back: (() -> Void)? = previews.canGoBack ? { previews.back() } : nil
            FilePreviewViewer(request: page.request, store: store, back: back, close: previews.close)
        }
    }
}

struct MarkdownHeading: Hashable {
    let slug: String

    init(_ label: String) {
        slug = String(label.lowercased().filter {
            $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == " "
        }).replacingOccurrences(of: " ", with: "-")
    }
}

private struct FilePreviewLinks: ViewModifier {
    var agent: NativeTarget?
    var available = true
    var document: FilePreviewRequest?
    var reader: ScrollViewProxy?
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            guard enabled, available else { return .discarded }
            if ChatFileLinks.isWeb(url) {
                #if MULTPLX_UI_TESTS
                ChatClickDiagnostics.recordLink(url)
                return .handled
                #else
                return .systemAction
                #endif
            }
            if let reader, url.absoluteString.hasPrefix("#"), let fragment = url.fragment(percentEncoded: false) {
                reader.scrollTo(MarkdownHeading(fragment), anchor: .top)
                return .handled
            }
            guard let previews else { return .discarded }
            previews.open(href: url.absoluteString, agent: agent, from: document)
            return .handled
        })
    }
}
