import SwiftUI
import WebKit

@MainActor
struct CompanionBrowserView: View {
    @State private var pages = [CompanionBrowserPage()]
    @State private var index = 0
    @Environment(\.isEnabled) private var enabled
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            tabs.padding(8)
            Divider()
            controls(pages[index]).padding(8)
            Divider()
            if enabled { content(pages[index]) } else { Color.clear }
        }
        .frame(minWidth: 320, minHeight: 240)
        .onChange(of: enabled) { _, active in
            if !active { editing = false }
        }
        .onDisappear { clear() }
    }

    private var tabs: some View {
        HStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(Array(pages.enumerated()), id: \.element.id) { position, page in
                            HStack(spacing: 4) {
                                Button(page.selected?.origin ?? "New tab") { index = position }
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                                    .accessibilityIdentifier("companion.browser.tab.\(position)")
                                Button("Close tab", systemImage: "xmark") { close(position) }
                                    .labelStyle(.iconOnly).font(.caption)
                                    .accessibilityIdentifier("companion.browser.close.\(position)")
                            }
                            .buttonStyle(.plain)
                            .padding(6)
                            .background(position == index ? Color.accentColor.opacity(0.14) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .id(page.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: pages[index].id) { _, id in proxy.scrollTo(id) }
            }
            Button("New tab", systemImage: "plus") {
                pages.append(CompanionBrowserPage())
                index = pages.count - 1
                editing = true
            }
            .accessibilityIdentifier("companion.browser.new")
            Button("Clear browsing data", systemImage: "trash") { clear() }
                .help("Close every browser tab and clear browsing data")
                .accessibilityIdentifier("companion.browser.clear")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private func controls(_ page: CompanionBrowserPage) -> some View {
        @Bindable var page = page
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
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
                    .textFieldStyle(.roundedBorder)
                    .focused($editing)
                    .onSubmit { editing = false; page.visit() }
                    .accessibilityIdentifier("companion.browser.address")
                Button("Go", systemImage: "arrow.right.circle.fill") { editing = false; page.visit() }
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
            if let address = page.selected {
                Label(address.origin, systemImage: address.isLocal ? "desktopcomputer" : "globe")
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("companion.browser.origin")
            }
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
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "globe").font(.title)
                Text("Private tab").font(.headline)
                Text("Enter an HTTPS URL or a running preview such as http://localhost:3000. Each site has temporary data. Use your default browser for sign-in.")
                    .foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func close(_ position: Int) {
        pages.remove(at: position).discard()
        if pages.isEmpty { pages = [CompanionBrowserPage()] }
        if position < index || index >= pages.count { index -= 1 }
    }

    private func clear() {
        pages.forEach { $0.discard() }
        pages = [CompanionBrowserPage()]
        index = 0
    }
}

private struct BrowserContent: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        if let window = view.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: view) {
            window.makeFirstResponder(nil)
        }
    }
}
