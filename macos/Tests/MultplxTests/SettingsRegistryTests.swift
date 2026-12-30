import Foundation
import Testing
@testable import Multplx

struct SettingsRegistryTests {
    @Test func allVisiblePagesAndControlsHaveUniqueSearchableIDs() {
        let expected: [[SetupSection]] = [
            [.chat, .appearance, .instructions, .widgets],
            [.projects, .github],
            [.models, .library, .skills, .mcp, .secrets, .usage],
            [.preferences, .tools]
        ]
        #expect(SetupSection.groups.map(\.pages) == expected)
        let registry = SettingsRegistry(demo: false)
        let pages = SetupSection.navigation
        #expect(pages.count == 14)
        #expect(!pages.contains { $0.isLink })
        #expect(Set(registry.entries.map(\.id)).count == registry.entries.count)
        for page in pages {
            #expect(registry.search(page.label).first?.id == page.identifier)
            #expect(SettingsRegistry.controls.contains { $0.section == page })
        }
        for entry in registry.entries {
            #expect(pages.contains(entry.section))
            #expect(entry.location.hasPrefix(entry.section.label))
            #expect(registry.search(entry.label).contains(entry))
        }
        for widget in WidgetKind.allCases {
            #expect(registry.search(widget.title).contains { $0.id == "widgets." + widget.rawValue })
        }
        for provider in ChatHarness.allCases {
            #expect(registry.search(provider.packageName).contains { $0.id == "models." + provider.rawValue })
            #expect(registry.search(provider.settingsName + " diagnostics").first?.id == "tools.provider." + provider.rawValue)
        }
    }

    @Test func secretsSearchUsesOnlyFixedLabelsAndHidesWorkspaceControlsInDemo() {
        let registry = SettingsRegistry(demo: false)
        #expect(SetupSection.secrets.identifier == "settings-secrets")
        #expect(SetupSection.secrets.shortcut == nil)
        #expect(registry.search("keychain").first?.id == "secrets.add")
        #expect(registry.search("rotate").contains { $0.id == "secrets.list" })
        #expect(registry.search("agent permissions").contains { $0.id == "secrets.list" })
        #expect(registry.search("always ask").contains { $0.id == "secrets.list" })
        #expect(registry.search("always allow").contains { $0.id == "secrets.list" })
        #expect(registry.entries.filter { $0.section == .secrets }.map(\.id) ==
                ["settings-secrets", "secrets.add", "secrets.list"])
        let demo = SettingsRegistry(demo: true)
        #expect(demo.entries.filter { $0.section == .secrets }.map(\.id) == ["settings-secrets"])
    }

    @Test func registeredControlsAndPaneAnchorsStayInSync() throws {
        let mac = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sources = mac.appending(path: "Sources/Multplx")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        let target = #/\.settingsTarget\("([a-zA-Z]+\.[a-zA-Z]+)"[\),]/#
        var anchors = Set<String>()
        for file in files where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
            for match in code.matches(of: target) { anchors.insert(String(match.1)) }
        }
        // These rows derive their stable IDs from the option, role or provider.
        anchors.formUnion(["appearance.background", "appearance.text"])
        anchors.formUnion(["models.orchestrator", "models.workers", "models.researchers", "models.current"])
        anchors.formUnion(WidgetKind.allCases.map { "widgets." + $0.rawValue })
        anchors.formUnion(ChatHarness.allCases.map { "models." + $0.rawValue })
        anchors.formUnion(ChatHarness.allCases.map { "tools.provider." + $0.rawValue })
        let registered = Set(SettingsRegistry.controls.map(\.id))
        #expect(anchors.subtracting(registered).isEmpty, "Add search metadata for new Settings controls.")
        #expect(registered.subtracting(anchors).isEmpty, "A search result must reveal a real control.")
    }

    @Test func permissionContextsAliasesAndOptionsStaySeparate() {
        let registry = SettingsRegistry(demo: false)
        let matches = registry.search("  PÉRMISSIONS\n")
        #expect(matches.map(\.id) == [
            "chat.permissions", "chat.defaults", "secrets.list", "preferences.workers", "preferences.cli"
        ])
        #expect(matches.prefix(2).allSatisfy { $0.location == "Chat › Permissions" })
        #expect(matches.first?.label == "Permissions for current conversation")
        #expect(matches.dropFirst().first?.label == "Permissions for new sessions")
        #expect(registry.search("global permissions").first?.id == "chat.defaults")
        #expect(registry.search("chat limit").first?.id == "chat.permissions")
        #expect(registry.search("parallel").first?.id == "preferences.concurrent")
        #expect(registry.search("steer").first?.id == "chat.busy")
        #expect(registry.search("queue").first?.id == "chat.busy")
        #expect(registry.search("prompt suggestions").first?.id == "chat.suggestions")
        #expect(registry.search("autocomplete").first?.location == "Chat › Workspace")
        #expect(SettingsRegistry(demo: false, hidden: ["chat.suggestions"]).search("prompt suggestions").isEmpty)
        #expect(registry.search("wide").first?.id == "appearance.width")
        #expect(registry.search("reason").first?.id == "chat.effort")
        #expect(registry.search("14 days").first?.id == "usage.period")
        #expect(registry.search("worker default").contains { $0.id == "models.workers" })
        #expect(registry.search("unregistered-unique-search-term").isEmpty)
        #expect(registry.search("  \n").isEmpty)
        #expect(registry.search("—").isEmpty)
    }

    @Test func visibilityAndNewControlsUseTheSameRegistry() {
        let extra = SettingsEntry(.appearance, "appearance.example", "Example control", "Text", "increase readability")
        let registry = SettingsRegistry(demo: false, hidden: ["tools.automatic"], controls: SettingsRegistry.controls + [extra])
        #expect(registry.search("readability") == [extra])
        #expect(registry.search("automatic checks").isEmpty)
        let demo = SettingsRegistry(demo: true)
        #expect(demo.search("parallel").isEmpty)
        #expect(demo.search("worker access").isEmpty)
        #expect(demo.search("preferences").first?.section == .preferences)
        #expect(demo.search("text color").first?.section == .appearance)
    }

    @Test func providerChoicesUseVisibleLabelsAndNeverReadTheCurrentValue() {
        let tier = ModelControl(id: "serviceTier", name: "Service tier", category: "tier", values: ["hiddenvalue"])
        let option = ModelControl(id: "speed", name: "Model speed", category: "speed",
                                  current: "opaque-current-value", values: ["basic", "rapid", "sk-notpublic", "unsafe"],
                                  groups: ["rapid": ["Priority"], "unsafe": ["user@example.test"]])
        let restricted = ModelControl(id: "apiKey", name: "API key", values: ["hiddenfixture"])
        let registry = SettingsRegistry(demo: false, options: [option, restricted, tier], efforts: ["Thorough"])
        let target = SettingsRegistry.chatOptionID(option)
        #expect(registry.search("service tier").isEmpty)
        #expect(registry.search("hiddenvalue").isEmpty)
        #expect(registry.search("model speed").first?.id == target)
        #expect(registry.search("rapid").first?.id == target)
        #expect(registry.search("priority").first?.id == target)
        #expect(registry.search("thorough").first?.id == "chat.effort")
        #expect(registry.search("opaque-current-value").isEmpty)
        #expect(registry.search("hiddenfixture").isEmpty)
        #expect(registry.search("notpublic").isEmpty)
        #expect(registry.search("unsafe").isEmpty)
        #expect(registry.search("user@example.test").isEmpty)
        #expect(SettingsRegistry(demo: false).search("service tier").isEmpty)
        #expect(SettingsRegistry(demo: false, options: [option, option]).search("rapid").isEmpty)
    }

    @Test func conditionalEntriesDisappearWithoutDisablingTheirPage() {
        let unavailable = SettingsAvailability(githubConnected: false, instructionsEditable: false,
                                               importedUsage: false, canUndo: false, hasGroups: false)
        let available = SettingsAvailability(githubConnected: true, instructionsEditable: true,
                                             importedUsage: true, canUndo: true, hasGroups: true)
        let absent = SettingsRegistry(demo: false, hidden: unavailable.hidden)
        let present = SettingsRegistry(demo: false, hidden: available.hidden)
        for id in ["github.account", "github.repositories", "instructions.editor", "instructions.save",
                   "instructions.revert", "preferences.undo", "usage.clearImport", "projects.rename", "projects.delete"] {
            #expect(!absent.entries.contains { $0.id == id })
            #expect(present.entries.contains { $0.id == id })
        }
        #expect(absent.search("GitHub").first?.section == .github)
        #expect(absent.search("Personal instructions").first?.section == .instructions)
        #expect(absent.search("new group").first?.id == "projects.newGroup")
        #expect(absent.search("imported chats").isEmpty)
        #expect(absent.search("load full directory").first?.id == "library.info")
        #expect(absent.search("include project").first?.id == "library.filters")
    }

    @Test func keyboardCursorClampsAndResetsOnNewSearchAndClear() {
        var state = SettingsSearch()
        state.query = "permissions"
        let matches = SettingsRegistry(demo: false).search(state.query)
        #expect(state.filtering)
        #expect(state.selected(in: matches)?.id == "chat.permissions")
        state.move(1, count: matches.count)
        #expect(state.selected(in: matches)?.id == "chat.defaults")
        state.move(10, count: matches.count)
        #expect(state.selected(in: matches) == matches.last)
        state.move(-10, count: matches.count)
        #expect(state.cursor == 0)
        state.move(1, count: matches.count)
        state.query = "No such control"
        #expect(state.cursor == 0)
        state.move(1, count: 0)
        #expect(state.selected(in: []) == nil)
        state.query = ""
        #expect(!state.filtering)
    }

    @Test func oldDeepLinksRevealTheirReplacementWithoutExtraPages() {
        let registry = SettingsRegistry(demo: false)
        for legacy in [SetupSection.graph, .workspace, .notifications, .menuBar] {
            #expect(!SetupSection.navigation.contains(legacy))
            #expect(registry.entries.contains { $0.id == legacy.legacyTarget && $0.section == legacy.destination })
        }
        #expect(SetupSection.github.destination == .github)
        #expect(!SetupSection.github.isLink)
        #expect(SetupSection.allCases.filter(\.isLink) == [.tasks])
        for term in ["terminal", "browser", "private tabs", "shell text size", "workspace shortcuts"] {
            #expect(registry.search(term).isEmpty)
        }
    }
}
