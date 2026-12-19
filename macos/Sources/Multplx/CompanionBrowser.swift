import SwiftUI
import WebKit

@MainActor
struct CompanionBrowserView: View {
    @State private var tabs: CompanionBrowserTabs
    private let workspace: Workspace?
    @Environment(\.isEnabled) private var enabled
    @FocusState private var editing: Bool
    @State private var sharingError = false
    @State private var confirmClear = false

    init(tabs: CompanionBrowserTabs? = nil, workspace: Workspace? = nil) {
        _tabs = State(initialValue: tabs ?? CompanionBrowserTabs())
        self.workspace = workspace
    }

    var body: some View {
        let page = tabs.current
        VStack(spacing: 0) {
            tabStrip.padding(.horizontal, 14).padding(.vertical, 5)
            Divider()
            controls(page).padding(.horizontal, 16).padding(.vertical, 9)
            Group {
                if enabled { content(page) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AstraStyle.base)
            footer(page).padding(.horizontal, 16).padding(.vertical, 6)
        }
        .frame(minWidth: 320, minHeight: 240)
        .onChange(of: enabled) { _, active in
            if !active { editing = false }
        }
        .onChange(of: page.id, initial: true) { _, _ in
            editing = page.selected == nil
            sharingError = false
        }
        .onDisappear {
            editing = false
            page.view?.pauseAllMediaPlayback(completionHandler: nil)
        }
        .alert("Clear all private tabs?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Tabs", role: .destructive) { tabs.clear() }
        } message: {
            Text("This closes all pages and removes their temporary website data.")
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(Array(tabs.pages.enumerated()), id: \.element.id) { position, page in
                            HStack(spacing: 8) {
                                Button(page.selected?.origin ?? "New tab") { tabs.select(position) }
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
                                    .accessibilityAddTraits(position == tabs.index ? .isSelected : [])
                                    .accessibilityIdentifier("companion.browser.tab.\(position)")
                                    .help(page.selected?.origin ?? "New tab")
                                AstraIconButton("Close tab", icon: "x", size: 12) { tabs.close(page) }
                                    .accessibilityValue(page.selected?.origin ?? "New tab")
                                    .accessibilityIdentifier("companion.browser.close.\(position)")
                            }
                            .buttonStyle(.plain)
                            .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 2)
                            .background(.primary.opacity(position == tabs.index ? 0.07 : 0),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .id(page.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: tabs.current.id, initial: true) { _, id in proxy.scrollTo(id) }
            }
            AstraIconButton("New private tab", icon: "plus") { tabs.add() }
                .accessibilityIdentifier("companion.browser.new")
            AstraIconButton("Close all tabs and clear browsing data", icon: "trash") { confirmClear = true }
                .accessibilityIdentifier("companion.browser.clear")
        }
    }

    private func controls(_ page: CompanionBrowserPage) -> some View {
        @Bindable var page = page
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                AstraIconButton("Back", icon: "chevron-left") { page.view?.goBack() }
                    .disabled(!page.back).accessibilityIdentifier("companion.browser.back")
                AstraIconButton("Forward", icon: "chevron-right") { page.view?.goForward() }
                    .disabled(!page.forward).accessibilityIdentifier("companion.browser.forward")
                if page.loading {
                    AstraIconButton("Stop", icon: "stop") { page.stop() }
                        .accessibilityIdentifier("companion.browser.stop")
                } else {
                    AstraIconButton("Reload", icon: "refresh") { page.view?.reload() }
                        .disabled(page.view == nil).accessibilityIdentifier("companion.browser.reload")
                }
                TextField("HTTPS or localhost URL", text: $page.input, prompt: Text("Address"))
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 9))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(editing ? AstraStyle.text : AstraStyle.muted, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    .focused($editing)
                    .onSubmit { editing = false; page.visit() }
                    .accessibilityIdentifier("companion.browser.address")
                AstraIconButton("Go", icon: "arrow-right") { editing = false; page.visit() }
                    .disabled(page.input.isEmpty)
                    .accessibilityIdentifier("companion.browser.go")
                AstraIconButton("Open the current page in your default browser", icon: "open-external") {
                    if let url = page.externalURL { NSWorkspace.shared.open(url) }
                }
                .disabled(page.externalURL == nil || page.loading)
                .accessibilityIdentifier("companion.browser.external")
            }
            if let error = page.error {
                Text(error).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("companion.browser.error")
            }
        }
    }

    @ViewBuilder
    private func content(_ page: CompanionBrowserPage) -> some View {
        if let webView = page.view {
            BrowserContent(webView: webView).id(ObjectIdentifier(webView))
        } else if page.loading {
            ProgressView()
        } else {
            VStack(spacing: 8) {
                AstraIcon("browser", size: 30).foregroundStyle(AstraStyle.muted)
                Text("Open a site or local preview").font(.headline)
                Text(verbatim: "Use HTTPS or try a local address like\nhttp://localhost:3000")
                    .foregroundStyle(AstraStyle.muted).font(.callout).multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            .padding()
        }
    }

    private func footer(_ page: CompanionBrowserPage) -> some View {
        HStack(spacing: 10) {
            if let address = page.selected {
                AstraIcon(address.isLocal ? "monitor" : "browser", size: 14)
                Text(address.origin).font(.caption.monospaced()).textSelection(.enabled)
                    .help(address.origin)
                    .accessibilityIdentifier("companion.browser.origin")
            } else {
                Text("Use your default browser for sign-in.").font(.caption)
            }
            AstraInfoButton("Private tabs") {
                Text("Each tab keeps temporary site data. Hiding the browser keeps tabs open. Close a tab to clear its data.")
                Text("Use your default browser for sign-in. Only links without a query or fragment can go into a draft.")
            }
            .accessibilityIdentifier("companion.browser.privacy")
            Spacer(minLength: 0)
            if sharingError { Text("The draft is unavailable. Reopen the conversation.").font(.caption) }
            if let workspace, workspace.host.isReady, let target = workspace.host.snapshot?.main?.target,
               let url = page.shareableURL {
                Button {
                    guard tabs.current === page, page.shareableURL == url,
                          workspace.host.isReady, workspace.host.snapshot?.main?.target == target else {
                        sharingError = true
                        return
                    }
                    do {
                        try workspace.chat.appendLink(url, to: target)
                        workspace.showPrimaryChat()
                    } catch { sharingError = true }
                } label: {
                    HStack(spacing: 6) {
                        AstraIcon("row-link", size: 14)
                        Text("Add to Orchestrator draft")
                    }
                }
                .accessibilityLabel("Add link to Orchestrator chat")
                .help("Add only this address to the draft. Review it before sending.")
                .accessibilityIdentifier("companion.browser.draft")
            }
        }
    }
}

private struct BrowserContent: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        if let window = view.window, let responder = window.firstResponder as? NSView,
           responder === view || responder.isDescendant(of: view) {
            window.makeFirstResponder(nil)
        }
    }
}
