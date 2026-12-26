import ScrollChrome
import AppKit
import Observation

/// The workspace owns unsaved buffers even while the board is hidden.
@MainActor final class WidgetNotesStore: NSObject {
    private var pages: [NotesWidgetFile: NotesWidgetPage] = [:]

    private let center: NotificationCenter

    private let handoff: WidgetHandoff

    init(center: NotificationCenter = .default, handoff: WidgetHandoff? = nil) {
        self.center = center
        self.handoff = handoff ?? WidgetHandoff()
    }

    private func observeLifecycle() {
        for event in [NSApplication.didResignActiveNotification, NSApplication.didHideNotification,
                      NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(flushForHide(_:)), name: event, object: nil)
        }
        center.addObserver(self, selector: #selector(willTerminate(_:)), name: NSApplication.willTerminateNotification,
                           object: nil)
    }

    func page(for file: NotesWidgetFile) -> NotesWidgetPage {
        if let page = pages[file] { return page }
        if pages.isEmpty { observeLifecycle() }
        let page = NotesWidgetPage(file: file, handoff: handoff)
        pages[file] = page
        return page
    }

    @objc private func flushForHide(_ note: Notification) { pages.values.forEach { $0.flush() } }
    @objc private func willTerminate(_ note: Notification) { _ = finishSaving() }

    func finishSaving() -> Bool {
        pages.values.forEach { $0.flush() }
        pages.values.forEach { $0.waitForSave() }
        return pages.values.allSatisfy { !$0.unsaved }
    }

    func confirmQuit() -> Bool {
        if finishSaving() { return true }
        let alert = NSAlert()
        alert.messageText = "Notes couldn’t be saved"
        alert.informativeText = "Keep Multplx open to copy your text or try again. Quitting will lose unsaved changes."
        alert.addButton(withTitle: "Cancel Quit")
        alert.addButton(withTitle: "Quit Without Saving")
        return alert.runModal(outsideCancel: .alertFirstButtonReturn) == .alertSecondButtonReturn
    }
}

@Observable @MainActor final class NotesWidgetPage {
    enum Phase { case idle, loading, unavailable, ready }
    private(set) var phase = Phase.idle
    private(set) var text = ""
    private(set) var loadID = UUID()
    private(set) var problem: NotesWidgetFile.Failure?
    private(set) var unsaved = false

    private let writer: NotesWidgetWriter
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var queued: UUID?

    private let handoff: WidgetHandoff
    var acceptsEdits: Bool { !handoff.pending }

    init(file: NotesWidgetFile, handoff: WidgetHandoff? = nil) {
        writer = NotesWidgetWriter(file: file)
        self.handoff = handoff ?? WidgetHandoff()
    }

    func open() async {
        guard !unsaved, phase != .loading else { return }
        phase = .loading
        do {
            text = try await writer.load()
            loadID = UUID()
            phase = .ready
        } catch {
            phase = .unavailable
        }
    }

    func edit(_ value: String) {
        guard acceptsEdits, phase == .ready else { return }
        text = value
        unsaved = true
        queued = nil
        // Periodic autosave even during uninterrupted typing.
        guard delay == nil else { return }
        delay = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        delay?.cancel()
        delay = nil
        guard unsaved, queued == nil else { return }
        let id = UUID()
        queued = id
        writer.save(text) { [weak self] failure in
            guard let self, self.queued == id else { return }
            self.complete(failure)
        }
    }

    private func complete(_ failure: NotesWidgetFile.Failure?) {
        queued = nil
        problem = failure
        unsaved = failure != nil
    }

    fileprivate func waitForSave() {
        if queued != nil { complete(writer.waitForSave()) }
    }

    var summary: String {
        if phase == .unavailable { return "Unavailable" }
        if unsaved { return "Unsaved" }
        return "On this Mac"
    }
}

/// Only the serial queue accesses the previous bytes and result. Never wait
/// for a MainActor callback from the queue, including during termination.
private final class NotesWidgetWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Multplx.Notes", qos: .utility)
    private let file: NotesWidgetFile
    private var previous: Data?
    private var result: NotesWidgetFile.Failure?

    init(file: NotesWidgetFile) { self.file = file }

    func load() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    let bytes = try file.read()
                    guard let value = String(data: bytes ?? Data(), encoding: .utf8) else {
                        throw NotesWidgetFile.Failure.unavailable
                    }
                    previous = bytes
                    return value
                })
            }
        }
    }

    func save(_ text: String, completion: @escaping @MainActor @Sendable (NotesWidgetFile.Failure?) -> Void) {
        queue.async { [self] in
            do {
                let data = Data(text.utf8)
                try file.save(data, replacing: previous)
                previous = data
                result = nil
            } catch {
                result = error as? NotesWidgetFile.Failure ?? .unavailable
            }
            DispatchQueue.main.async { [result] in completion(result) }
        }
    }

    // Only called on quit. All disk I/O runs in the preceding asynchronous blocks.
    func waitForSave() -> NotesWidgetFile.Failure? { queue.sync { result } }
}
