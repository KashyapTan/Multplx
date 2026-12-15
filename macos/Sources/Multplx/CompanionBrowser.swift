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
            .background(.black.opacity(0.4))
            footer(page).padding(.horizontal, 16).padding(.vertical, 10)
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
                                Button("Close tab", systemImage: "xmark") { tabs.close(page) }
                                    .labelStyle(.iconOnly).font(.caption)
                                    .accessibilityIdentifier("companion.browser.close.\(position)")
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(.primary.opacity(position == tabs.index ? 0.07 : 0),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .id(page.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: tabs.current.id, initial: true) { _, id in proxy.scrollTo(id) }
            }
            Button("New tab", systemImage: "plus") { tabs.add() }
                .help("New private tab")
                .accessibilityIdentifier("companion.browser.new")
            Button("Clear browsing data", systemImage: "trash") { confirmClear = true }
                .help("Close every browser tab and clear browsing data")
                .accessibilityIdentifier("companion.browser.clear")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private func controls(_ page: CompanionBrowserPage) -> some View {
        @Bindable var page = page
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Button("Back", systemImage: "chevron.left") { page.view?.goBack() }
                    .disabled(!page.back).accessibilityIdentifier("companion.browser.back")
                Button("Forward", systemImage: "chevron.right") { page.view?.goForward() }
                    .disabled(!page.forward).accessibilityIdentifier("companion.browser.forward")
                if page.loading {
                    Button("Stop", systemImage: "xmark") { page.stop() }
                        .accessibilityIdentifier("companion.browser.stop")
                } else {
                    Button("Reload", systemImage: "arrow.clockwise") { page.view?.reload() }
                        .disabled(page.view == nil).accessibilityIdentifier("companion.browser.reload")
                }
                TextField("HTTPS or localhost URL", text: $page.input)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
                    .focused($editing)
                    .onSubmit { editing = false; page.visit() }
                    .accessibilityIdentifier("companion.browser.address")
                Button("Go") { editing = false; page.visit() }
                    .buttonStyle(.bordered)
                    .disabled(page.input.isEmpty)
                    .accessibilityIdentifier("companion.browser.go")
                Button("Open externally", systemImage: "safari") {
                    if let url = page.externalURL { NSWorkspace.shared.open(url) }
                }
                .help("Open the current page in your default browser")
                .disabled(page.externalURL == nil || page.loading)
                .accessibilityIdentifier("companion.browser.external")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            if let error = page.error {
                Text(error).foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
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
                Image(systemName: "globe").font(.title)
                Text("Private tab").font(.headline)
                Text("Enter an HTTPS address or a running preview such as http://localhost:3000. Each site has temporary data. Use your default browser for sign-in.")
                    .foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
            .padding()
        }
    }

    private func footer(_ page: CompanionBrowserPage) -> some View {
        HStack(spacing: 10) {
            if let address = page.selected {
                Label(address.origin, systemImage: address.isLocal ? "desktopcomputer" : "globe")
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("companion.browser.origin")
            } else {
                Text("HTTPS and local previews").font(.caption)
            }
            Spacer()
            if sharingError { Text("The draft is unavailable. Reopen the conversation.").font(.caption) }
            if let workspace, workspace.host.isReady, let target = workspace.host.snapshot?.main?.target,
               let url = page.shareableURL {
                Button("Add link to Orchestrator chat") {
                    guard tabs.current === page, page.shareableURL == url,
                          workspace.host.isReady, workspace.host.snapshot?.main?.target == target else {
                        sharingError = true
                        return
                    }
                    do {
                        try workspace.chat.appendLink(url, to: target)
                        workspace.showPrimaryChat()
                    } catch { sharingError = true }
                }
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
