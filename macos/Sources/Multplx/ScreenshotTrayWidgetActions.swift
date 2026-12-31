import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct TrayClipboard {
    var read: () -> TrayContent?
    var write: (Data, String, Int) -> Bool
    var changeCount: () -> Int

    static let system = TrayClipboard {
        let board = NSPasteboard.general
        return readItem(types: board.types ?? [], data: board.data(forType:), string: board.string(forType:))
    } write: { data, type, expectedChange in
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .init(type)) else { return false }
        let board = NSPasteboard.general
        guard board.changeCount == expectedChange else { return false }
        board.prepareForNewContents(with: .currentHostOnly)
        return board.writeObjects([item])
    } changeCount: { NSPasteboard.general.changeCount }

    static func readItem(types: [NSPasteboard.PasteboardType],
                         data: (NSPasteboard.PasteboardType) -> Data?,
                         string: (NSPasteboard.PasteboardType) -> String?) -> TrayContent? {
        let images: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier)]
        if let format = images.first(where: types.contains) {
            return data(format).map(TrayContent.image)
        }
        guard types.contains(.string) else { return nil }
        return string(.string).map(TrayContent.text)
    }
}

@MainActor @Observable
final class CopyTray {
    let store: CopyTrayStore
    private let clipboard: TrayClipboard
    private(set) var active = false
    private let writes: CopyTrayWrites
    private var copyIntent: UUID?
    @ObservationIgnored private var generation = UUID()
    var canCopy: Bool { active && writes.accepting && !writes.busy }
    var working: Bool { copyIntent != nil || !writes.accepting || writes.busy }
    private(set) var items: [TrayEntry] = []
    var preview: TrayEntry? {
        didSet { if oldValue != preview { copyIntent = nil } }
    }
    var copied: UUID?
    var problem: String?

    convenience init(store: CopyTrayStore, writes: CopyTrayWrites) {
        self.init(store: store, writes: writes, clipboard: .system)
    }

    init(store: CopyTrayStore, writes: CopyTrayWrites, clipboard: TrayClipboard) {
        self.store = store
        self.writes = writes
        self.clipboard = clipboard
    }

    func mount(collapsed: Bool) async {
        if collapsed { deactivate() } else { active = true }
        let session = UUID()
        generation = session
        await writes.drain()
        do {
            let stored = try await store.list()
            if !Task.isCancelled && generation == session { items = stored }
        } catch {
            if !Task.isCancelled && generation == session { report(error) }
        }
    }

    func deactivate() {
        generation = UUID()
        active = false
        copyIntent = nil
        preview = nil
        copied = nil
        problem = nil
    }

    func show(_ item: TrayEntry) {
        guard active, items.contains(item) else { return }
        preview = item
    }

    @discardableResult
    func paste() -> Task<Void, Never>? {
        guard active, writes.accepting, preview == nil else { return nil }
        do {
            guard let content = clipboard.read() else { throw CopyTrayError.noContent }
            return try writes.enqueue(bytes: content.byteCount) { [self] in
                do {
                    try await store.save(content)
                    items = try await store.list()
                    copied = nil
                } catch { report(error) }
            }
        } catch {
            report(error)
            return nil
        }
    }

    @discardableResult
    func copy(_ item: TrayEntry) -> Task<Void, Never>? {
        guard canCopy, items.contains(item), preview == nil || preview == item else { return nil }
        let session = generation
        let origin = preview
        let intent = UUID()
        let change = clipboard.changeCount()
        copyIntent = intent
        copied = nil
        return Task {
            defer { if copyIntent == intent { copyIntent = nil } }
            do {
                let original = try await store.original(item)
                guard active, writes.accepting, session == generation, copyIntent == intent, preview == origin,
                      items.contains(item), !Task.isCancelled else { return }
                guard clipboard.changeCount() == change else { throw CopyTrayError.changed }
                guard clipboard.write(original.data, original.type, change) else { throw CopyTrayError.clipboard }
                copied = item.id
            } catch {
                if session == generation && copyIntent == intent && !Task.isCancelled { report(error) }
            }
        }
    }

    @discardableResult
    func confirmRemoval(_ item: TrayEntry) -> Task<Void, Never>? {
        guard active, !working, preview == item else { return nil }
        do {
            return try writes.enqueue { [self] in
                do {
                    try await store.remove(item)
                    preview = nil
                    items.removeAll { $0 == item }
                    if copied == item.id { copied = nil }
                } catch { report(error) }
            }
        } catch {
            report(error)
            return nil
        }
    }

    private func report(_ error: Error) {
        problem = ((error as? CopyTrayError) ?? .storage).errorDescription
    }
}

// The tray participates in the window's ordinary Edit > Paste responder chain.
// Never install a key monitor or inspect the pasteboard during menu validation.
@MainActor
final class CopyTrayPasteTarget: NSView {
    var onPaste: (() -> Void)?
    var enabled = false {
        didSet {
            if !enabled, let window, window.firstResponder === self {
                window.makeFirstResponder(nil)
            }
        }
    }
    override var acceptsFirstResponder: Bool { enabled }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func focus() {
        guard enabled, let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(self)
    }

    private var focused: Bool {
        guard let window else { return false }
        return Self.acceptsPaste(enabled: enabled, isFirstResponder: window.firstResponder === self,
                                 hasSheet: window.attachedSheet != nil, hidden: isHiddenOrHasHiddenAncestor)
    }

    static func acceptsPaste(enabled: Bool, isFirstResponder: Bool, hasSheet: Bool, hidden: Bool) -> Bool {
        enabled && isFirstResponder && !hasSheet && !hidden
    }

    @objc func paste(_ sender: Any?) {
        if focused { onPaste?() }
    }

    static func handles(key: String?, modifiers: NSEvent.ModifierFlags, focused: Bool) -> Bool {
        focused && key?.lowercased() == "v" && modifiers.intersection([.command, .shift, .control, .option]) == .command
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, Self.handles(key: event.charactersIgnoringModifiers,
              modifiers: event.modifierFlags, focused: focused) else {
            return super.performKeyEquivalent(with: event)
        }
        if !event.isARepeat { paste(nil) }
        return true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard focused, AstraInputMode.shared.keyboard else { return }
        NSColor.labelColor.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).stroke()
    }
}

struct CopyTrayFocusRing: NSViewRepresentable {
    let target: CopyTrayPasteTarget
    let onPaste: () -> Void

    func makeNSView(context: Context) -> CopyTrayPasteTarget { target }
    func updateNSView(_ target: CopyTrayPasteTarget, context: Context) {
        target.enabled = context.environment.isEnabled
        target.onPaste = onPaste
    }
    static func dismantleNSView(_ target: CopyTrayPasteTarget, coordinator: ()) {
        target.enabled = false
        target.onPaste = nil
    }
}
