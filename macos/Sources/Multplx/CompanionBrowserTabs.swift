import Foundation
import WebKit

enum CompanionBrowserLink {
    static func allows(_ url: URL) -> Bool {
        CompanionBrowserAddress(url.absoluteString) != nil
    }

    static func canShare(_ url: URL) -> Bool {
        allows(url) && url.query == nil && url.fragment == nil
    }
}

/// Tabs belong to the user's workspace, never to an agent's execution.
/// Hiding the sheet detaches the view. Closing a tab destroys its ephemeral store.
@MainActor @Observable
final class CompanionBrowserTabs {
    private(set) var pages = [CompanionBrowserPage()]
    private(set) var index = 0
    var current: CompanionBrowserPage { pages[index] }

    func add() {
        pages.append(CompanionBrowserPage())
        select(pages.count - 1)
    }

    func select(_ position: Int) {
        guard pages.indices.contains(position), position != index else { return }
        current.view?.pauseAllMediaPlayback(completionHandler: nil)
        index = position
    }

    @discardableResult
    func open(_ url: URL) -> Bool {
        guard CompanionBrowserLink.allows(url) else { return false }
        // Follow a user-selected task link without navigating away from a
        // page, an in-progress request or an unsubmitted address.
        if current.selected != nil || !current.input.isEmpty { add() }
        current.input = url.absoluteString
        current.visit()
        return true
    }

    func close(_ page: CompanionBrowserPage) {
        guard let position = pages.firstIndex(where: { $0 === page }) else { return }
        page.discard()
        pages.remove(at: position)
        if pages.isEmpty { pages = [CompanionBrowserPage()] }
        if position < index || index >= pages.count { index -= 1 }
    }

    func clear() {
        pages.forEach { $0.discard() }
        pages = [CompanionBrowserPage()]
        index = 0
    }
}
