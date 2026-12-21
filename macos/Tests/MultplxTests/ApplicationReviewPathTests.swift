import SwiftUI
import Testing
@testable import Multplx

extension NativeSessionTests {
    @Test(arguments: ["add_mcp", "library_add_local"]) @MainActor
    func serverRequestKeepsPathsBehindInspection(operation: String) async throws {
        let directory = "/fixture/private tools"
        let data = directory + "/Q1=Report"
        let config = "/fixture/Project #2/config.json"
        var server: ApplicationValues = [
            "name": .string("example"), "command": .string(directory + "/serve"),
            "args": .list([.string("--data=" + data), .string("./local/data"), .string("--offline"),
                           .string("--config=../relative/a=b"), .string("run /fixture/private"),
                           .string("--config=" + config), .string("--pass-through"), .string("/fixture/input")])
        ]
        var fields = ApplicationValues()
        if operation == "add_mcp" {
            server["transport"] = .string("stdio")
            server["targets"] = .list([.string("codex")])
        } else {
            server["cwd"] = .string(directory)
            fields["choices"] = .list([.object(["id": .string("tool"), "revision": .string("current"),
                                                "providers": .list([.string("codex")]), "roles": .list([.string("reviewer")]),
                                                "enabled": .boolean(true)])])
        }
        fields["server"] = .object(server)
        let rows = ApplicationFields.rows(.object(fields))
        let paths = rows.filter(\.path)
        #expect(paths.map(\.text) == [data, "./local/data", "../relative/a=b", config, "/fixture/input", directory + "/serve"]
            + (operation == "add_mcp" ? [] : [directory]))
        #expect(rows.filter(\.inspect).map(\.text) == ["run /fixture/private"])
        #expect(paths.prefix(3).map(\.name) == ["server.args[0] --data=", "server.args[1]", "server.args[3] --config="])
        #expect(paths.dropFirst(3).prefix(2).map(\.name) == ["server.args[5] --config=", "server.args[7]"])
        let view = HostedView(ApplicationFields(fields: fields, previous: [:]).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label.contains(text) || $0.value.contains(text) }
                || view.displayedText(matching: { $0.contains(text) }) != nil
        }
        try await view.wait(for: "inspect and copy controls") {
            let buttons = view.widgetElements().filter { $0.role == .button }
            return buttons.filter { $0.label == "Copy path" }.count == paths.count
                && buttons.filter { $0.label == "Show path" }.count == paths.count
        }
        #expect(visible("--config=") && visible("codex"))
        #expect(visible("--offline") && visible("--pass-through"))
        #expect(!visible("Private value"))
        #expect(!visible("fixture") && !visible("relative") && !visible("local/data"))
        try await view.pressWidget("Inspect argument")
        try await view.wait(for: "complete literal argument") { visible("run /fixture/private") }
    }
}
