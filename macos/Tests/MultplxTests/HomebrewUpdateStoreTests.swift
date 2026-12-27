import Foundation
import Testing
@testable import Multplx

private actor TapReplies: GitHubTransport {
    var versions: [UInt64]
    private(set) var requests = 0
    private let wait: Bool

    init(_ versions: [UInt64], wait: Bool = false) {
        self.versions = versions
        self.wait = wait
    }

    func send(_ request: URLRequest) async throws -> GitHubResponse {
        requests += 1
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.timeoutInterval <= 10)
        #expect(request.url?.query == nil)
        if wait { try await Task.sleep(for: .seconds(60)) }
        guard !versions.isEmpty else { throw GitHubError.invalid }
        let version = versions.removeFirst()
        if version == 0 { throw URLError(.notConnectedToInternet) }
        let formula = """
        class Multplx < Formula
          url "https://github.com/KashyapTan/Multplx/archive/\(String(repeating: "b", count: 40)).tar.gz"
          version "\(version)"
          sha256 "\(String(repeating: "c", count: 64))"

          bottle do
            sha256 arm64_tahoe: "\(String(repeating: "d", count: 64))"
          end
        end
        """
        return GitHubResponse(code: 200, payload: Data(formula.utf8))
    }
}

@MainActor
struct HomebrewUpdateStoreTests {
    private let app = URL(fileURLWithPath: "/Applications/Multplx.app")
    private let keg = HomebrewUpdateCheck(channel: "homebrew", identifier: MacAppRelease.product + ".brew",
                                          app: URL(fileURLWithPath: "/prefix/Cellar/multplx/168/libexec/Multplx.app"),
                                          sourceVersion: "200")

    @Test func comparableSourceMetadataDoesNotGrantInstallation() throws {
        let keg = try #require(keg)
        #expect(keg.installed == 168 && keg.isKeg && !keg.isRelease)
        for (channel, suffix) in [("development", ".dev"), ("release", "")] {
            let identifier = MacAppRelease.product + suffix
            let check = try #require(HomebrewUpdateCheck(channel: channel, identifier: identifier,
                                                         app: app, sourceVersion: "168"))
            #expect(!check.isKeg && check.installed == 168)
            #expect(check.isRelease == (channel == "release"))
            for version: String? in [nil, "", "0", "01", "1.2.3", "brew-168", "18446744073709551616"] {
                #expect(HomebrewUpdateCheck(channel: channel, identifier: identifier,
                                            app: app, sourceVersion: version) == nil)
            }
        }
        #expect(HomebrewUpdateCheck(channel: "testing", identifier: MacAppRelease.product + ".tests",
                                    app: app, sourceVersion: "2") == nil)
        #expect(HomebrewUpdateCheck(channel: "homebrew", identifier: MacAppRelease.product + ".brew",
                                    app: app, sourceVersion: "168") == nil)
    }

    @Test func scheduleIsThrottledManualCheckBypassesAndOfflineClearsOffer() async {
        let replies = TapReplies([168, 169, 0, 167, 170])
        var instant = ContinuousClock.now
        let store = HomebrewUpdateStore(tap: keg, transport: replies, now: { instant })
        await store.refresh(ifDue: true)
        #expect(store.latest == 168 && store.available == nil)
        instant = instant.advanced(by: .seconds(21599))
        await store.refresh(ifDue: true)
        #expect(await replies.requests == 1)
        instant = instant.advanced(by: .seconds(1))
        await store.refresh(ifDue: true)
        #expect(store.available == 169)
        await store.refresh()
        #expect(store.failed && !store.checking && store.available == nil && store.release == nil)
        instant = instant.advanced(by: .seconds(1799))
        await store.refresh(ifDue: true)
        #expect(await replies.requests == 3)
        instant = instant.advanced(by: .seconds(1))
        await store.refresh(ifDue: true)
        #expect(store.latest == 167 && store.available == nil && !store.failed)
        await store.refresh()
        #expect(store.available == 170)
    }

    @Test func unsupportedBuildDoesNotFetch() async {
        let replies = TapReplies([169])
        let store = HomebrewUpdateStore(tap: nil, transport: replies)
        await store.monitor()
        await store.refresh()
        #expect(await replies.requests == 0)
        #expect(!store.failed && store.available == nil)
    }

    @Test func unlinkedKegNeitherQueriesTapNorKeepsCachedOfferOnActivation() async throws {
        let files = FileManager.default
        let prefix = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: prefix) }
        let bundle = prefix.appending(path: "Cellar/multplx/168/libexec/Multplx.app")
        let contents = bundle.appending(path: "Contents")
        try files.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": MacAppRelease.product + ".brew", "MultplxChannel": "homebrew",
                     "CFBundlePackageType": "APPL", "CFBundleExecutable": "Multplx"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appending(path: "Info.plist"))
        let loaded = try #require(Bundle(url: bundle))
        let tap = try #require(HomebrewUpdateCheck.running(loaded))
        let replies = TapReplies([169])
        let store = HomebrewUpdateStore(tap: tap, transport: replies)
        await store.refresh()
        #expect(await replies.requests == 0)
        #expect(store.failed && store.available == nil)

        let link = prefix.appending(path: "opt/multplx")
        let tool = prefix.appending(path: "bin/brew")
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: tool)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let receipt = #"{"source":{"tap":"kashyaptan/multplx","spec":"stable","versions":{"stable":"168"}}}"#
        try Data(receipt.utf8).write(to: prefix.appending(path: "Cellar/multplx/168/INSTALL_RECEIPT.json"))
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "../Cellar/multplx/168")
        await store.refresh()
        try #require(store.available == 169)
        await store.refresh(ifDue: true)
        #expect(store.available == 169 && !store.failed)

        try files.createDirectory(at: prefix.appending(path: "Cellar/multplx/169"), withIntermediateDirectories: true)
        try files.removeItem(at: link)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "../Cellar/multplx/169")
        await store.refresh(ifDue: true)
        #expect(store.failed && store.available == nil && store.release == nil)
        #expect(await replies.requests == 1)
    }

    @Test func cancellingForegroundCheckDiscardsResultAndConcurrentRefreshIsCoalesced() async throws {
        let replies = TapReplies([169], wait: true)
        let store = HomebrewUpdateStore(tap: keg, transport: replies)
        let check = Task { await store.monitor() }
        defer { check.cancel() }
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while await replies.requests == 0, ContinuousClock.now < end { await Task.yield() }
        try #require(store.checking)
        await store.refresh()
        check.cancel()
        await check.value
        #expect(await replies.requests == 1)
        #expect(!store.failed && !store.checking && store.available == nil)
    }
}
