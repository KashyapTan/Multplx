import Foundation
import Testing
@testable import Multplx

/// A terminal transcript advances only on the specified keys. Repeated reads
/// exercise the same stabilization and stale-screen checks as a live picker.
@MainActor
private final class MenuPane: SlashMenuPane {
    struct Frame {
        let text: String
        let x: Int
        let y: Int
        var styled = ""

        static let claude = Frame(text: "──────────\n❯\n──────────", x: 2, y: 1)

        static func claudePicker(current: Int = 1, selected: Int = 1, effort: String = "High") -> Self {
            let choices = ["Default", "Sonnet"].enumerated().map { index, name in
                "\(selected == index + 1 ? "❯ " : "")\(index + 1). \(name)\(current == index + 1 ? " ✔" : "")  Model \(index + 1)"
            }
            return Frame(text: """
                ──────────
                Select model
                \(choices.joined(separator: "\n"))
                ● \(effort) effort ←/→ to adjust
                s to use this session only · Enter to save · Esc to cancel
                """, x: 2, y: selected + 1)
        }

        static let cursor = Frame(text: "→ Plan, search, build anything\n\n\nGPT-5\n/tmp", x: 0, y: 4,
                                  styled: "\u{1b}[2m→ \u{1b}[0;7mPlan, search, build anything")

        static func completion(_ draft: String, selected: String = "model") -> Self {
            Frame(text: "→ \(draft)\n\n\n→ /\(selected)  Current \(selected) status", x: 0, y: 3)
        }

        static func cursorPicker(current: Int = 0, selected: Int = 0) -> Self {
            func screen(styled: Bool) -> String {
                let choices = ["GPT-5", "GPT-5.1"].enumerated().map { index, title in
                    let marker = styled ? "\u{1b}[36m→ \u{1b}[39m " : "→  "
                    let name = styled && index == current ? "\u{1b}[32m\(title)\u{1b}[39m" : title
                    return (index == selected ? marker : "") + name
                }
                return """
                    → Plan, search, build anything


                    Available models

                    Filter:

                    \(choices.joined(separator: "\n"))
                    Type to filter • Enter to select • Tab to edit
                    """
            }
            return Frame(text: screen(styled: false), x: 0, y: 9, styled: screen(styled: true))
        }
    }

    let home = URL(fileURLWithPath: "/tmp/" + UUID().uuidString)
    let pane = "%12"
    let sessionID = UUID().uuidString
    var frame: Frame
    var steps: ArraySlice<([String], Frame)>
    var verified = true

    init(_ frame: Frame, _ steps: [([String], Frame)] = []) {
        self.frame = frame
        self.steps = steps[...]
    }

    func verify(forInput: Bool) throws -> (x: Int, y: Int) {
        guard forInput, verified else { throw ChatFailure.unavailable("Owner changed") }
        return (frame.x, frame.y)
    }

    func screen(y: Int) -> SlashTerminalScreen { SlashTerminalScreen(frame.text, y: y) }
    func hasNoTypedContent(y: Int) -> Bool { frame.text == Frame.claude.text }
    func activate(_ invocation: SlashInvocation) throws { try advance([invocation.text]) }

    func tmuxCommand(_ arguments: [String]) throws -> String {
        if arguments == ["display-message", "-p", "-t", pane, "#{pane_current_path}"] { return "/tmp" }
        if arguments.starts(with: ["capture-pane"]), arguments.contains("-e"), arguments.contains(pane) {
            return frame.styled
        }
        try #require(arguments.starts(with: ["send-keys", "-t", pane]))
        try advance(Array(arguments.dropFirst(3)))
        return ""
    }

    private func advance(_ keys: [String]) throws {
        let step = steps.popFirst()
        let next = try #require(step, "Unexpected terminal input \(keys)")
        try #require(keys == next.0)
        frame = next.1
    }
}

@MainActor
struct TerminalMenuTests {
    @Test func claudeAppliesOnlyToTheCurrentSessionAndRechecksIt() async throws {
        let pane = MenuPane(.claude, [
            (["/model"], .claudePicker()), (["Escape"], .claude),
            (["/model"], .claudePicker()), (["Down"], .claudePicker(selected: 2)), (["s"], .claude),
            (["/model"], .claudePicker(current: 2, selected: 2)), (["Escape"], .claude)
        ])
        let adapter = ClaudeTerminalCommands(pane: pane)
        let setting = try #require(try await adapter.setting(effortOnly: false))
        let options = try #require(setting.sections.first?.options)
        #expect(options.map(\.title) == ["Default", "Sonnet"])
        #expect(options.filter(\.isSelected).map(\.title) == ["Default"])
        await #expect(throws: ChatFailure.self) { try await setting.apply("unknown") }
        try await setting.apply("Sonnet")
        #expect(pane.steps.isEmpty)
        pane.verified = false
        await #expect(throws: ChatFailure.self) { try await setting.apply("Sonnet") }
    }

    @Test func claudeDiscoversEffortBoundsAndConfirmsTheNewLevelWithoutChangingModel() async throws {
        let pane = MenuPane(.claude, [
            (["/model"], .claudePicker()),
            (["Left"], .claudePicker(effort: "Low")), (["Left"], .claudePicker(effort: "Low")),
            (["Right"], .claudePicker()), (["Right"], .claudePicker()), (["Escape"], .claude),
            (["/model"], .claudePicker()), (["Left"], .claudePicker(effort: "Low")), (["s"], .claude),
            (["/model"], .claudePicker(effort: "Low")), (["Escape"], .claude)
        ])
        let adapter = ClaudeTerminalCommands(pane: pane)
        let setting = try #require(try await adapter.setting(effortOnly: true))
        let options = try #require(setting.sections.first?.options)
        #expect(options.map(\.id) == ["Low", "High"])
        #expect(options.filter(\.isSelected).map(\.id) == ["High"])
        try await setting.apply("Low")
        #expect(pane.steps.isEmpty)
    }

    @Test func claudeRejectsSettingsWhenThePickerChanges() async throws {
        let pane = MenuPane(.claude, [
            (["/model"], .claudePicker()), (["Escape"], .claude),
            (["/model"], .claudePicker(effort: "Low")), (["Escape"], .claude)
        ])
        let adapter = ClaudeTerminalCommands(pane: pane)
        let setting = try #require(try await adapter.setting(effortOnly: false))
        await #expect(throws: ChatFailure.self) { try await setting.apply("Sonnet") }
        #expect(pane.steps.isEmpty)
    }

    @Test(arguments: [true, false]) func cursorChecksSelectionAndRequiresConfirmation(confirmed: Bool) async throws {
        let type = ["-l", "--", "/model"]
        let pane = MenuPane(.cursor, [
            (type, .completion("/model")), (["Enter"], .cursorPicker()), (["Escape"], .cursor),
            (type, .completion("/model")), (["Enter"], .cursorPicker()),
            (["Down"], .cursorPicker(selected: 1)), (["Enter"], .cursor),
            (type, .completion("/model")), (["Enter"], .cursorPicker(current: confirmed ? 1 : 0, selected: 1)),
            (["Escape"], .cursor)
        ])
        let adapter = CursorTerminalCommands(verifiedPane: pane)
        let setting = try #require(try await adapter.modelSetting())
        let options = try #require(setting.sections.first?.options)
        let choice = try #require(options.last)
        #expect(choice.title == "GPT-5.1")
        #expect(choice.confirmation?.contains("default model") == true)
        if confirmed {
            try await setting.apply(choice.id)
        } else {
            await #expect(throws: ChatFailure.self) { try await setting.apply(choice.id) }
        }
        #expect(pane.steps.isEmpty)
    }

    @Test func cursorPermissionDiscoveryNeverSubmitsACommand() async throws {
        let controls = ["sandbox", "auto-review", "run-everything"]
        let pane = MenuPane(.cursor)
        for name in controls {
            pane.steps.append((["-l", "--", "/" + name], .completion("/" + name, selected: name)))
            pane.steps.append((Array(repeating: "BSpace", count: name.count + 1), .cursor))
        }
        let adapter = CursorTerminalCommands(verifiedPane: pane)
        let setting = try #require(try await adapter.permissionStatus())
        let options = try #require(setting.sections.first?.options)
        #expect(options.map(\.id) == controls)
        #expect(options.allSatisfy { !$0.isEnabled && $0.detail.contains($0.id) })
        await #expect(throws: ChatFailure.self) { try await setting.apply("sandbox") }
        #expect(pane.steps.isEmpty)
    }

    @Test func cursorProtectsDraftsAndLeavesArgumentsForManualReview() async throws {
        let pane = MenuPane(.completion("/unsent"))
        let adapter = CursorTerminalCommands(verifiedPane: pane)
        await #expect(throws: ChatFailure.self) { _ = try await adapter.commands() }
        pane.frame = .cursor
        pane.steps = [
            (["-l", "--", "/"], .completion("/")), (["BSpace"], .cursor),
            (["-l", "--", "/model"], .completion("/model")), (["-l", "--", " alternate"], .completion("/model alternate"))
        ]
        let result = try await adapter.commands()
        #expect(result.sessionID == pane.sessionID)
        #expect(result.commands.map(\.name) == ["model"])
        await #expect(throws: ChatFailure.self) { try await adapter.activate(SlashInvocation("/model alternate")) }
        #expect(pane.steps.isEmpty)
    }
}
