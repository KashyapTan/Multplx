import AppKit
import Foundation
import Testing
@testable import Multplx

@Test @MainActor
func statusMarksUseTemplateRenderingAtMenuBarSize() {
    let mark = AppBrand.statusMark
    let attention = AppBrand.attentionMark
    #expect(mark.isTemplate && attention.isTemplate)
    #expect(mark.size == NSSize(width: 26, height: 17))
    #expect(attention.size == mark.size)
    #expect(mark.tiffRepresentation != attention.tiffRepresentation)
}

@Test
func statusSectionsKeepCompletedWorkAvailableAlongsideAttention() throws {
    let sample = PortfolioSnapshot.preview
    let active = Set(StatusScope.active.tasks(in: sample).map(\.taskID))
    let completed = Set(StatusScope.completed.tasks(in: sample).map(\.taskID))
    #expect(active.contains("checkout"))
    #expect(completed == ["inventory", "docs"])
    #expect(active.isDisjoint(with: completed))
    #expect(sample.attention.contains { $0.taskKey.hasSuffix("#task:inventory") })
    #expect(StatusScope.active.tasks(in: nil).isEmpty)

    let claimed = try PortfolioSnapshot.decode(Data("""
        {"snapshot":{"mx_home":"/example","portfolio":{"schema":"mx-portfolio.v1","tasks":[
          {"key":"claim","id":"claim","state":"done","completion":{"kind":"worker-reported-done"}},
          {"key":"archived","id":"archived","state":"retired"}
        ]}}}
        """.utf8))
    #expect(StatusScope.active.tasks(in: claimed).map(\.taskID) == ["claim"])
    #expect(StatusScope.completed.tasks(in: claimed).isEmpty)
}

@Test @MainActor
func consoleProcessStartsAtLaidOutSizeAndReceivesPTYResizes() async throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    let sizes = scratch.appendingPathComponent("sizes")
    let script = """
        /bin/stty size > "$1"
        while IFS= read -r line; do
            /bin/stty size >> "$1"
        done
        """
    let viewport = ConsoleViewport(fontSize: ConsoleTypography.defaultSize) { terminal in
        terminal.startProcess(executable: "/bin/sh", args: ["-c", script, "console-fixture", sizes.path])
    }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { viewport.stop(); window.close() }
    window.contentView = viewport
    viewport.layoutSubtreeIfNeeded()

    func gridSize() -> [Int] {
        let grid = viewport.terminal.terminalDimensions
        return [grid.rows, grid.cols]
    }

    func recordedSize(at index: Int) async throws -> [Int] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            let rows = try? String(contentsOf: sizes, encoding: .utf8).split(separator: "\n")
            if let rows, rows.indices.contains(index) {
                let dimensions = rows[index].split(separator: " ").compactMap { Int($0) }
                if dimensions.count == 2 { return dimensions }
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("The console fixture did not report PTY size \(index).")
        return []
    }

    let initial = try await recordedSize(at: 0)
    #expect(initial == gridSize())
    #expect((initial.last ?? 0) >= 80)
    #expect(viewport.terminal.frame == viewport.bounds)

    window.setContentSize(NSSize(width: 790, height: 420))
    viewport.layoutSubtreeIfNeeded()
    viewport.terminal.send(txt: "size\n")
    let resized = try await recordedSize(at: 1)
    #expect(resized == gridSize())
    #expect((resized.last ?? 0) > (initial.last ?? 0))
    #expect((resized.first ?? 0) > (initial.first ?? 0))
    #expect(viewport.terminal.frame == viewport.bounds)

    viewport.setFontSize(ConsoleTypography.defaultSize + 2)
    viewport.terminal.send(txt: "size\n")
    let zoomed = try await recordedSize(at: 2)
    #expect(zoomed == gridSize())
    #expect((zoomed.last ?? 0) < (resized.last ?? 0))
    #expect(viewport.terminal.font.pointSize == CGFloat(ConsoleTypography.defaultSize + 2))
    #expect(ConsoleTypography.clamp(Int.max) == ConsoleTypography.maximumSize)
    #expect(ConsoleTypography.clamp(Int.min) == ConsoleTypography.minimumSize)
}
