import Combine
import SwiftUI

/// Session state is memory-only. Constructing or restoring a view is inert.
@MainActor @Observable
public final class PersonalShellTabs {
    private(set) var sessions: [ShellTab] = []
    private(set) var selected: UUID?
    private var nextNumber = 1
    private var termination: AnyCancellable?
    var current: ShellTab? { sessions.first { $0.id == selected } }

    public let homeDirectory: URL
    var launchFailed = false

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.shutdown() }
    }

    public func openIfEmpty() {
        if sessions.isEmpty { open(in: homeDirectory) }
    }

    func open(in directory: URL) {
        do {
            try open(ShellLaunch(directory: directory, home: homeDirectory))
        } catch {
            launchFailed = true
        }
    }

    func open(_ launch: ShellLaunch) throws {
        launchFailed = false
        let tab = try ShellTab(number: nextNumber, launch: launch)
        tab.terminal.isSelected = { [weak self, id = tab.id] in self?.selected == id }
        nextNumber += 1
        sessions.append(tab)
        selected = tab.id
    }

    func select(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        selected = id
    }

    public func confirmClosingShells() -> Bool {
        let active = sessions.filter { !$0.process.closed }
        return active.isEmpty || Self.confirmClose(active.map(\.title).joined(separator: ", "))
    }

    static func confirmClose(_ names: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Close active terminals?"
        alert.informativeText = "Closing \(names) ends the shell sessions and may stop running jobs. Unsaved work could be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Close")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func close(_ tab: ShellTab, confirm: (String) -> Bool) {
        guard tab.process.closed || confirm(tab.title),
              let index = sessions.firstIndex(where: { $0 === tab }) else { return }
        tab.process.close()
        sessions.remove(at: index)
        if selected == tab.id {
            selected = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
        }
    }

    func shutdown() {
        for tab in sessions { tab.process.close() }
        sessions.removeAll()
        selected = nil
    }
}

@MainActor
public struct PersonalShellView: View {
    private let directory: URL
    @State private var tabs: PersonalShellTabs
    private let onLastClose: () -> Void
    private var iconProvider: (@MainActor (String, CGFloat) -> NSImage?)?
    private var startFolderControl: (@MainActor (URL) -> AnyView)?
    @State private var showingShortcuts = false

    public init(directory: URL, tabs: PersonalShellTabs? = nil, onLastClose: @escaping () -> Void = {}) {
        self.directory = directory
        self.onLastClose = onLastClose
        _tabs = State(initialValue: tabs ?? PersonalShellTabs())
    }

    /// The hosting app supplies its own template artwork without a resource dependency here.
    public func shellIcons(_ provider: @escaping @MainActor (String, CGFloat) -> NSImage?) -> Self {
        var view = self
        view.iconProvider = provider
        return view
    }

    /// Keep the app's path controls outside the terminal module and its process.
    public func shellStartFolder<Control: View>(
        @ViewBuilder _ control: @escaping @MainActor (URL) -> Control
    ) -> Self {
        var view = self
        view.startFolderControl = { AnyView(control($0)) }
        return view
    }

    private func icon(_ name: String, fallback: String, size: CGFloat = 16) -> some View {
        Group {
            if let image = iconProvider?(name, size) {
                Image(nsImage: image).renderingMode(.template)
            } else {
                Image(systemName: fallback).font(.system(size: size))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    public var body: some View {
        VStack(spacing: 0) {
            tabStrip
            if let current = tabs.current {
                TerminalSurface(tab: current)
                    .id(current.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .background(Color(white: 0.045))
                HStack(spacing: 10) {
                    if let message = current.exitMessage {
                        Text(message)
                        startFolderControl?(current.directory)
                        Spacer()
                        Button("New Terminal") { tabs.open(in: directory) }
                    } else {
                        icon("terminal", fallback: "terminal", size: 14)
                        Text("zsh").monospaced()
                        startFolderControl?(current.directory)
                        Spacer()
                        shortcuts
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 20).frame(minHeight: 42)
            } else {
                ContentUnavailableView {
                    Label {
                        Text("Personal terminal")
                    } icon: {
                        icon("terminal", fallback: "terminal", size: 32)
                    }
                } description: {
                    Text("Start at home or choose a folder. Commands use your Mac account’s file access.")
                }
            }
        }
        .alert("Couldn’t open the terminal", isPresented: $tabs.launchFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that the folder is available and you have permission to open it.")
        }
    }

    private func toolButton(_ title: String, icon name: String, fallback: String, help: String? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon(name, fallback: fallback)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(help ?? title)
    }

    private var shortcuts: some View {
        toolButton("Terminal shortcuts", icon: "keyboard", fallback: "keyboard") {
            showingShortcuts.toggle()
        }
        .accessibilityIdentifier("terminal-shortcuts")
        .popover(isPresented: $showingShortcuts) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Terminal shortcuts").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("⌃C").accessibilityLabel("Control C")
                        Text("Interrupt the foreground job")
                    }
                    GridRow {
                        Text("⌃Z").accessibilityLabel("Control Z")
                        Text("Suspend the foreground job")
                    }
                    GridRow {
                        Text("jobs").monospaced()
                        Text("List jobs")
                    }
                    GridRow {
                        Text("fg").monospaced()
                        Text("Resume in the foreground")
                    }
                }
            }
            .foregroundStyle(.primary)
            .padding(16)
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tabs.sessions) { tab in
                            let selected = tab.id == tabs.selected
                            Button { tabs.select(tab.id) } label: {
                                Text(tab.exitMessage == nil ? tab.title : "\(tab.title) · Exited")
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(.primary.opacity(selected ? 0.07 : 0),
                                                in: RoundedRectangle(cornerRadius: 7))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(tab.id)
                        }
                    }
                }
                .onChange(of: tabs.selected, initial: true) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            toolButton("New Terminal", icon: "plus", fallback: "plus", help: "New personal shell in your home folder") {
                tabs.open(in: directory)
            }
            .accessibilityIdentifier("terminal-new")
            toolButton("Open in Folder…", icon: "folder-plus", fallback: "folder.badge.plus",
                       help: "New terminal in a folder…", action: chooseFolder)
                .accessibilityIdentifier("terminal-folder")
            if let current = tabs.current {
                toolButton("Close \(current.title)", icon: "x", fallback: "xmark") {
                    tabs.close(current, confirm: PersonalShellTabs.confirmClose)
                    if tabs.sessions.isEmpty { onLastClose() }
                }
                .accessibilityIdentifier("terminal-close")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "New Personal Terminal"
        panel.prompt = "Open Terminal"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        if panel.runModal() == .OK, let chosen = panel.url { tabs.open(in: chosen) }
    }
}
