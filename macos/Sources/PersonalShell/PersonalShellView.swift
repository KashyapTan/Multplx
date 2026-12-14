import Combine
import SwiftUI

/// Session state is memory-only. Creating the panel or selecting Terminal
/// never launches anything, including after window restoration.
@MainActor @Observable
public final class PersonalShellTabs {
    private(set) var sessions: [ShellTab] = []
    private(set) var selected: UUID?
    private var nextNumber = 1
    private var termination: AnyCancellable?
    var current: ShellTab? { sessions.first { $0.id == selected } }

    public init() {
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.shutdown() }
    }

    func open(_ launch: ShellLaunch) throws {
        let tab = try ShellTab(number: nextNumber, launch: launch)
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
    @State private var failed = false

    public init(directory: URL, tabs: PersonalShellTabs? = nil) {
        self.directory = directory
        _tabs = State(initialValue: tabs ?? PersonalShellTabs())
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("This Mac", systemImage: "desktopcomputer").font(.headline)
                Spacer()
                Button("Open in Folder…", systemImage: "folder.badge.plus", action: chooseFolder)
                    .labelStyle(.iconOnly)
                    .help("New terminal in a folder…")
                    .accessibilityIdentifier("terminal-folder")
                Button("New Terminal", systemImage: "plus") { open(directory) }
                    .help("Start a clean zsh session in your home folder.")
                    .accessibilityIdentifier("terminal-new")
            }
            .padding(12)
            Divider()
            if let current = tabs.current {
                tabStrip
                Divider()
                TerminalSurface(tab: current)
                    .id(current.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor))
                Divider()
                HStack {
                    if let message = current.exitMessage {
                        Text(message)
                    } else {
                        Text("Started in \(current.directory.path)")
                            .truncationMode(.middle).lineLimit(1)
                            .help(current.directory.path)
                    }
                    Spacer()
                    Button("Close \(current.title)") {
                        tabs.close(current, confirm: PersonalShellTabs.confirmClose)
                    }
                    .accessibilityIdentifier("terminal-close")
                }
                .font(.caption).foregroundStyle(.secondary).padding(10)
            } else {
                ContentUnavailableView {
                    Label("Personal terminal", systemImage: "terminal")
                } description: {
                    Text("Open a clean zsh session in your home folder or choose a folder. Commands run with your Mac account’s file access. Your terminal stays separate from chat.")
                }
            }
        }
        .alert("Couldn’t open the terminal", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that the folder is available and you have permission to open it.")
        }
    }

    private var tabStrip: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tabs.sessions) { tab in
                        let selected = tab.id == tabs.selected
                        Button { tabs.select(tab.id) } label: {
                            Text(tab.exitMessage == nil ? tab.title : "\(tab.title) · Ended")
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.primary.opacity(selected ? 0.1 : 0), in: Capsule())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tab.directory.path)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(tab.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: tabs.selected, initial: true) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "New Personal Terminal"
        panel.prompt = "Open Terminal"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        if panel.runModal() == .OK, let chosen = panel.url { open(chosen) }
    }

    private func open(_ url: URL) {
        do {
            try tabs.open(ShellLaunch(directory: url, home: FileManager.default.homeDirectoryForCurrentUser))
        } catch {
            failed = true
        }
    }
}
