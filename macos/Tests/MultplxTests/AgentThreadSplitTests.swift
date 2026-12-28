import Foundation
import Testing
@testable import Multplx

struct AgentThreadSplitTests {
    @Test func draggingMovesOnlyTheDividerAndKeepsTheEditorUsableAtEveryZoom() {
        // At 861 the editor and side panel fit. At 1125 Threads fits too.
        // Neither boundary leaves any room to drag until the window grows.
        for threshold: CGFloat in [861, 1125] {
            for spare: CGFloat in [0, 15] {
                let layout = AgentThreadLayout(width: threshold + spare, showThreads: true, showRail: true,
                                               sideChat: true)
                #expect(layout.rail && !layout.railDrawer)
                #expect(layout.threads == (threshold == 1125))
                #expect(layout.resized(by: 60) == 320)
                #expect(layout.resized(by: -60) == 320 + spare)
            }
        }
        for percent in WorkspaceZoom.levels {
            let zoom = CGFloat(percent) / 100
            let width = 1920 / zoom
            for side in [false, true] {
                let layout = AgentThreadLayout(width: width, showThreads: true, showRail: true,
                                               sideChat: side, preferredWidth: 400)
                #expect(layout.threads && layout.rail)
                #expect(layout.resized(by: -56) == 456)
                #expect(layout.resized(by: 32) == 368)
                #expect(layout.resized(by: 10_000) == (side ? 320 : 270))
                let largest = layout.resized(by: -10_000)
                #expect(abs(width - layout.threadsWidth - largest - 2 - 540) < 0.01)
                // Shrinking the window only fits the saved preference.
                let smaller = AgentThreadLayout(width: 1240, showThreads: true, showRail: true,
                                                sideChat: side, preferredWidth: largest)
                #expect(smaller.railWidth == 435)
                #expect(smaller.resized(by: 16) == 419)
                #expect(smaller.resized(by: -16) == 435)
            }
        }
    }

    @Test func sideChatRestoresTheOriginalPanelAndRejectsStaleDismissal() {
        let origin = UUID(), other = UUID()
        for visible in [true, false] {
            var panels = AgentThreadPanels(showRail: visible)
            let original = panels.layout(width: 1240, parent: origin, preferredWidth: 304)
            #expect(original.rail == visible)
            #expect(!original.interceptsEscape)
            panels.sideChat = origin
            let active = panels.layout(width: 1240, parent: origin, preferredWidth: 420)
            #expect(active.rail && active.sideChat)
            #expect(active.railWidth == 420)
            #expect(!active.coversConversation && active.interceptsEscape)
            #expect(!panels.layout(width: 1240, parent: other).sideChat)
            #expect(!panels.layout(width: 1240, parent: nil).sideChat)
            let stale = panels.closeSideChat(for: other)
            #expect(!stale && panels.sideChat == origin)
            let closed = panels.closeSideChat(for: origin)
            let repeated = panels.closeSideChat(for: origin)
            #expect(closed && !repeated)
            #expect(panels.layout(width: 1240, parent: origin, preferredWidth: 304) == original)
        }
    }

    @Test func narrowerWindowsPrioritizeSideChatThenIsolateDrawerFocus() {
        let origin = UUID()
        var panels = AgentThreadPanels(sideChat: origin)
        let medium = panels.layout(width: 1050, parent: origin)
        #expect(!medium.threads && medium.rail && !medium.railDrawer)
        panels.open(.threads, width: 1050, parent: origin)
        let search = panels.layout(width: 1050, parent: origin)
        #expect(search.threadsDrawer && search.coversConversation && search.interceptsEscape)
        #expect(search.sideChat && search.rail)
        panels.drawer = nil
        let small = panels.layout(width: 850 / 1.3, parent: origin)
        #expect(!small.rail && small.railDrawer && small.coversConversation && small.interceptsEscape)
        #expect(small.resized(by: 500) == 320)
        #expect(small.resized(by: -500) <= 850 / 1.3 - 40)
        #expect(panels.layout(width: 250, parent: origin).railWidth == 250)
        #expect(panels.layout(width: 1240, parent: origin).threads)
        let closed = panels.closeSideChat(for: origin)
        #expect(closed)
        panels.open(.rail, width: 850, parent: origin)
        let tasks = panels.layout(width: 850, parent: origin)
        #expect(tasks.railDrawer && tasks.coversConversation && tasks.interceptsEscape)
        #expect(tasks.resized(by: -100) == 370)
        panels.closeTasks()
        #expect(!panels.layout(width: 850, parent: origin).interceptsEscape)
        #expect(panels.layout(width: 1240, parent: origin).rail)
        panels.closeTasks()
        #expect(!panels.layout(width: 1240, parent: origin).rail)
    }
}
