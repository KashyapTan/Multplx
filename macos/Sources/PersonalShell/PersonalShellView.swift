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

    public init(directory: URL, tabs: PersonalShellTabs? = nil, onLastClose: @escaping () -> Void = {}) {
        self.directory = directory
        self.onLastClose = onLastClose
        _tabs = State(initialValue: tabs ?? PersonalShellTabs())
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
                HStack(spacing: 16) {
                    if let message = current.exitMessage {
                        Text(message)
                        Spacer()
                        Button("New Terminal") { tabs.open(in: directory) }
                    } else {
                        Label("zsh", systemImage: "terminal")
                        Text("Started in \(current.directory.path)")
                            .truncationMode(.middle).lineLimit(1)
                            .help(current.directory.path)
                        Spacer()
                        Text("⌃Z  Suspend").help("Suspend the foreground job. Type jobs to list jobs or fg to resume.")
                        Text("⌃C  Interrupt").help("Interrupt the foreground job.")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 20).frame(minHeight: 42)
            } else {
                ContentUnavailableView {
                    Label("Personal terminal", systemImage: "terminal")
                } description: {
                    Text("Choose a folder or start in your home folder. Commands run with your Mac account’s file access.")
                }
            }
        }
        .alert("Couldn’t open the terminal", isPresented: $tabs.launchFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that the folder is available and you have permission to open it.")
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 12) {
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
                            .help(tab.directory.path)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(tab.id)
                        }
                    }
                }
                .onChange(of: tabs.selected, initial: true) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            Button("New Terminal", systemImage: "plus") { tabs.open(in: directory) }
                .help("New personal shell in your home folder")
                .accessibilityIdentifier("terminal-new")
            Button("Open in Folder…", systemImage: "folder.badge.plus", action: chooseFolder)
                .help("New terminal in a folder…")
                .accessibilityIdentifier("terminal-folder")
            if let current = tabs.current {
                Button("Close \(current.title)", systemImage: "xmark") {
                    tabs.close(current, confirm: PersonalShellTabs.confirmClose)
                    if tabs.sessions.isEmpty { onLastClose() }
                }
                .help("Close this terminal tab")
                .accessibilityIdentifier("terminal-close")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 5)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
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
