import Foundation
import Testing
@testable import Multplx

private actor FixtureLibraryVault: LibraryVault {
    private var entries = [[String]: [String: String]]()
    private(set) var loads = 0
    var count: Int { entries.count }

    func store(home: String, id: String, revision: String, values: [String: String]) {
        entries[[home, id, revision]] = values
    }

    func load(home: String, id: String, revision: String) throws -> [String: String] {
        loads += 1
        guard let values = entries[[home, id, revision]] else { throw NativeHostError.stale }
        return values
    }

    func remove(home: String, id: String, revision: String) {
        entries[[home, id, revision]] = nil
    }
}

extension ExtensionSettingsTests {
    private var approvedService: String {
        """
        {
          "id":"files","revision":"current","name":"files","source":"codex","kind":"mcp",
          "summary":"Files","detail":"https://example.org","warnings":[],"conflicts":[],"incompatible":{},
          "disabled":false,"manual":false,"environment":["FILES_TOKEN"],"imported":true,"changed":false,
          "providers":["codex"],"roles":["researcher"],"enabled":true,"saved_enabled":true,
          "authentication":"Enter FILES_TOKEN","source_values":true
        }
        """
    }

    @Test func approvedVariablesOnlyReadTheSpecificNamesInTheConfirmedRevision() throws {
        var reads = [String]()
        func variable(_ key: String) -> String? {
            reads.append(key)
            return "example"
        }
        for old in [approvedService.replacingOccurrences(of: "source_values\":true", with: "source_values\":false"),
                    approvedService.replacingOccurrences(of: "changed\":false", with: "changed\":true"),
                    approvedService.replacingOccurrences(of: "enabled\":true", with: "enabled\":false")] {
            let item = try JSONDecoder().decode(LibraryItem.self, from: Data(old.utf8))
            #expect(LibraryBindings.environment(item, variable: variable).isEmpty)
        }
        #expect(reads.isEmpty)
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(approvedService.utf8))
        #expect(LibraryBindings.environment(item, variable: variable) == ["FILES_TOKEN": "example"])
        #expect(reads == ["FILES_TOKEN"])
    }

    @Test func vaultRestoreUsesOnlyMatchingApprovalAndForgetSurvivesRestart() async throws {
        let domain = "LibraryVault." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let vault = FixtureLibraryVault()
        let original = LibraryBindings(defaults: defaults, vault: vault)
        let peer = ExtensionSettingsPeer([
            .catalog("{\"items\":[\(approvedService)],\"warnings\":[]}"),
            .catalog(#"{"supplied":true}"#)
        ])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(approvedService.utf8))
        let value = "generated-fixture-only"
        try await original.remember(home: target.homeID, item: item, values: ["FILES_TOKEN": value])
        #expect(await vault.count == 1)
        let data = try PropertyListSerialization.data(fromPropertyList: defaults.persistentDomain(forName: domain) ?? [:],
                                                       format: .xml, options: 0)
        #expect(data.range(of: Data(value.utf8)) == nil)
        let restarted = LibraryBindings(defaults: defaults, vault: vault)
        #expect(restarted.source(home: "other", item: item) == nil)
        let other = approvedService.replacingOccurrences(of: "current", with: "superseded")
        let changed = try JSONDecoder().decode(LibraryItem.self, from: Data(other.utf8))
        let restored = try await restarted.restore(host: host, target: target, item: changed)
        #expect(!restored)
        #expect(await vault.loads == 0)
        await restarted.restore(host: host, target: target)
        #expect(await peer.kinds == ["library_list", "library_environment"])
        #expect(await vault.loads == 1)
        try await restarted.remove(home: target.homeID, id: item.id, revision: "old")
        #expect(await vault.count == 1)
        try await restarted.remove(home: target.homeID, id: item.id, revision: item.revision)
        #expect(await vault.count == 0)
        await original.restore(host: host, target: target)
        #expect(await peer.calls.count == 2)
    }
}

extension ExtensionSettingsTests {
    @Test func selectedFilesRejectChangesLinksAndSharedPermissions() async throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: dir) }
        let path = dir.appending(path: "variable")
        func write(_ text: String, mode: Int = 0o600) throws {
            try Data(text.utf8).write(to: path, options: .atomic)
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: path.path)
        }

        try write("fixture", mode: 0o644)
        #expect(throws: Error.self) { try LibraryValueFile(selected: path) }
        try write("fixture\nanother-line")
        let multiline = try LibraryValueFile(selected: path)
        #expect(throws: Error.self) { try multiline.value() }
        try write(String(repeating: "a", count: 8195))
        #expect(throws: Error.self) { try LibraryValueFile(selected: path) }
        let value = "synthetic-auto-link-value"
        try write(value + "\r\n")
        let link = try LibraryValueFile(selected: path)
        #expect(try link.value() == value)
        let encoded = try JSONEncoder().encode(link)
        #expect(encoded.range(of: Data(value.utf8)) == nil)
        let peer = ExtensionSettingsPeer([.catalog(#"{"supplied":true}"#)])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(approvedService.utf8))
        let domain = "LibraryFile." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = FixtureLibraryVault()
        let storage = LibraryBindings(defaults: defaults, vault: fixture)
        try await storage.remember(home: target.homeID, item: item, values: [:], files: ["FILES_TOKEN": link])
        let fresh = LibraryBindings(defaults: defaults, vault: fixture)
        let restored = try await fresh.restore(host: host, target: target, item: item)
        #expect(restored)
        #expect(await fixture.count == 0)
        #expect(await fixture.loads == 0)
        try write("replacement")
        await #expect(throws: Error.self) { try await fresh.restore(host: host, target: target, item: item) }
        #expect(await peer.calls.count == 1)
        let symlink = dir.appending(path: "symbolic")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: path)
        #expect(throws: Error.self) { try LibraryValueFile(selected: symlink) }
        let hardlink = dir.appending(path: "extra")
        try manager.linkItem(at: path, to: hardlink)
        #expect(throws: Error.self) { try LibraryValueFile(selected: path) }
        try await fresh.remove(home: target.homeID, id: item.id)
        #expect(storage.files(home: target.homeID, item: item).isEmpty)
        #expect(manager.fileExists(atPath: path.path))
    }
}

extension ExtensionSettingsTests {
    @Test func rejectedInputDoesNotPreventTheNextServiceFromBinding() async throws {
        let domain = "LibraryBatch." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let storage = LibraryBindings(defaults: defaults, vault: FixtureLibraryVault(), variable: { _ in "fixture" })
        let peer = ExtensionSettingsPeer([.rejected, .catalog(#"{"supplied":true}"#)])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let first = try JSONDecoder().decode(LibraryItem.self, from: Data(approvedService.utf8))
        let second = try JSONDecoder().decode(LibraryItem.self,
            from: Data(approvedService.replacingOccurrences(of: "files", with: "other").utf8))
        let status = await storage.bind(host: host, target: target, ids: [first.id, second.id], items: [first, second])
        #expect(status.needsRefresh)
        #expect(status.notice?.contains(first.name) == true)
        #expect(await peer.calls.count == 2)
        #expect(storage.source(home: target.homeID, item: second) != nil)
    }
}
