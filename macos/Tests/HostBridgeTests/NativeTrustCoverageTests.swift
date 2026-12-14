import Foundation
import Testing
@testable import HostBridge

struct NativeTrustCoverageTests {
    // Only disposable metadata. No signing identity, executable or service
    // is required to reject an incompatible installation.
    private func withBundle(
        channel: String = "release", team: String? = nil,
        edit: (inout [String: Any]) -> Void = { _ in },
        inspect: (Bundle, URL) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = directory.appending(path: "Contents")
        let resources = contents.appending(path: "Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let id = "com.kashyaptan.multplx"
        var info = ["CFBundleIdentifier": id, "CFBundleName": "Fixture", "CFBundlePackageType": "APPL",
                    "CFBundleVersion": "17", "CFBundleShortVersionString": "1.2", "MultplxChannel": channel]
        info["MultplxTeamIdentifier"] = team
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        var manifest: [String: Any] = [
            "identifier": id, "channel": channel, "version": "1.2", "build": 17,
            "protocolMin": 1, "protocolMax": 1, "schemaMin": 1, "schemaMax": 1, "files": [String: String]()
        ]
        edit(&manifest)
        let url = resources.appending(path: "RuntimeManifest.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        let bundle = try #require(Bundle(url: directory))
        try #require(bundle.bundleIdentifier == id)
        try #require(bundle.infoDictionary?["MultplxChannel"] as? String == channel)
        try inspect(bundle, url)
    }

    @Test(arguments: ["identifier", "version", "build", "protocolMax", "schemaMin"])
    func manifestCannotRebindAnInstalledGeneration(_ field: String) throws {
        try withBundle(edit: { values in
            if field == "identifier" || field == "version" { values[field] = "unrelated" }
            else { values[field] = 2 }
        }) { bundle, _ in
            #expect(throws: (any Error).self) { try BundleManifest.verify(bundle) }
        }
    }

    @Test func releaseRejectsMissingOrMalformedTeamAndWrongChannel() throws {
        for team in [nil, "not a team", "ABC1234567"] as [String?] {
            try withBundle(team: team) { bundle, _ in
                do {
                    try BundleManifest.verify(bundle)
                    Issue.record("Unsigned metadata was treated as a release")
                } catch {
                    #expect(error.localizedDescription.contains("verified copy"))
                    #expect(!error.localizedDescription.contains(bundle.bundleURL.path))
                }
            }
        }
        // Even internally consistent metadata cannot give a development
        // channel the production app identifier.
        try withBundle(channel: "development") { bundle, _ in
            #expect(throws: (any Error).self) { try BundleManifest.verify(bundle) }
        }
    }

    @Test func missingOversizedAndMalformedManifestsFailClosed() throws {
        try withBundle { bundle, file in
            var data = try Data(contentsOf: file)
            data.append(Data(repeating: 32, count: 65_537 - data.count))
            try data.write(to: file)
            #expect(throws: (any Error).self) { try BundleManifest.verify(bundle) }
            try Data("{".utf8).write(to: file)
            #expect(throws: (any Error).self) { try BundleManifest.verify(bundle) }
            try FileManager.default.removeItem(at: file)
            #expect(throws: (any Error).self) { try BundleManifest.verify(bundle) }
        }
    }

    private final class Observer: Sendable {}

    @Test func unavailableRegistrationRejectsConsentAndReleasesReplacedObservers() async throws {
        // Never exercise these APIs from a registerable application process.
        try #require(Bundle.main.object(forInfoDictionaryKey: "MultplxTeamIdentifier") == nil)
        let host = BackgroundHost()
        try #require(!host.status.canEnable && !host.status.canDisable && !host.status.allowsConnection)
        weak var cursor: Observer?
        weak var disconnect: Observer?
        do {
            let first = Observer(), second = Observer()
            cursor = first
            disconnect = second
            host.onCursor { [first] _, _ in withExtendedLifetime(first) {} }
            host.onDisconnect { [second] in withExtendedLifetime(second) {} }
        }
        #expect(cursor != nil && disconnect != nil)
        host.onCursor { _, _ in Issue.record("A rejected host delivered an event") }
        host.onDisconnect { Issue.record("An unconnected host claimed a disconnect") }
        #expect(cursor == nil && disconnect == nil)
        await #expect(throws: BridgeFailure.self) { try await host.enable() }
        await #expect(throws: BridgeFailure.self) { try await host.disable() }
        let hello = Data(#"{"v":1,"op":"hello","id":"test"}"#.utf8)
        await #expect(throws: BridgeFailure.self) { try await host.exchange(hello) }
        #expect(!host.status.allowsConnection && !host.status.requiresApproval)
    }
}
