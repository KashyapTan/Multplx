import Foundation
import ServiceManagement
import Testing
@testable import HostBridge

struct RegistrationRecoveryTests {
    // Exercise the real persisted preference and lock. No Service Management
    // operation is performed by these test substitutes.
    private func withRegistration(_ body: (Registration) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let identity = ServiceIdentity(appID: "fixture", fingerprint: "signed-generation",
                                       appRequirement: "", serviceRequirement: "", executable: directory,
                                       home: directory.appending(path: "Workspace"), bundleURL: directory)
        try body(Registration(identity: identity))
    }

    @Test func failedFirstRegistrationRecoversOnlyOnExplicitRetry() throws {
        try withRegistration { job in
            var submissions = 0
            var state: SMAppService.Status = .notFound
            let pref = job.preference
            #expect(throws: BridgeFailure.self) {
                try job.register(.enable, verify: {}, readStatus: { state }) {
                    submissions += 1
                    #expect(pref.choice == .on)
                    throw BridgeFailure.interrupted
                }
            }
            // A fresh app process reads this same decision. Inspection never registers.
            let reopened = Registration(identity: job.identity)
            let blocked = BackgroundStatus.resolve(state, choice: reopened.preference.choice, verifiedAgent: true)
            #expect(blocked.canRetryRegistration)
            #expect(!blocked.canEnable && !blocked.canDisable && !blocked.allowsConnection && !blocked.allowsForeground)
            #expect(throws: BridgeFailure.self) {
                try reopened.register(.enable, verify: {}, readStatus: { state }) { submissions += 1 }
            }
            #expect(submissions == 1)
            try reopened.register(.retry, verify: {}, readStatus: { state }) {
                submissions += 1
                state = .enabled
            }
            #expect(submissions == 2)
            let registered = BackgroundStatus.resolve(state, choice: pref.choice, verifiedAgent: true)
            #expect(registered.allowsConnection && !registered.allowsForeground && !registered.canRetryRegistration)
        }
    }

    @Test func failedRetryDoesNotClearConsentOrClaimAWriter() throws {
        try withRegistration { job in
            var state: SMAppService.Status = .notFound
            #expect(throws: BridgeFailure.self) {
                try job.register(.enable, verify: {}, readStatus: { state }, submit: {})
            }
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { state }) { throw BridgeFailure.interrupted }
            }
            #expect(job.preference.choice == .on)
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { state }) { state = .requiresApproval }
            }
            let approval = BackgroundStatus.resolve(state, choice: job.preference.choice, verifiedAgent: true)
            #expect(approval.requiresApproval && !approval.allowsForeground && !approval.canRetryRegistration)
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { state }) { Issue.record("Retried pending approval") }
            }
            let absent = BackgroundStatus.resolve(.notRegistered, choice: job.preference.choice, verifiedAgent: true)
            #expect(absent.canDisable && !absent.allowsForeground && !absent.canRetryRegistration)
        }
    }

    @Test func missingOrForeignChoiceCannotAdoptAnExistingService() throws {
        try withRegistration { job in
            for state in [SMAppService.Status.enabled, .requiresApproval, .notFound] {
                #expect(throws: BridgeFailure.self) {
                    try job.register(.retry, verify: {}, readStatus: { state }) { Issue.record("Missing choice") }
                }
                let lost = BackgroundStatus.resolve(state, choice: job.preference.choice, verifiedAgent: true)
                #expect(!lost.allowsConnection && !lost.canRetryRegistration && !lost.canDisable)
                if state != .notFound { #expect(!lost.allowsForeground && !lost.canEnable) }
            }
            let file = job.preference.directory.appending(path: "choice")
            try Data("other-generation".utf8).write(to: file)
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { .notFound }) { Issue.record("Foreign generation") }
            }
            #expect(job.preference.choice == .foreign)
            try job.preference.set(.disabling)
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { .notFound }) { Issue.record("Disabling service") }
            }
            #expect(job.preference.choice == .disabling)
        }
    }

    @Test func retryRechecksCurrentSignatureAndLiveRelayLock() throws {
        try withRegistration { job in
            #expect(throws: BridgeFailure.self) {
                try job.register(.enable, verify: {}, readStatus: { .notFound }, submit: {})
            }
            #expect(!BackgroundStatus.resolve(.notFound, choice: .on).canRetryRegistration)
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: { throw BridgeFailure.signature },
                                 readStatus: { .notFound }) { Issue.record("Invalid signature") }
            }
            let lease = try ModeLock(job.preference.directory)
            defer { withExtendedLifetime(lease) {} }
            #expect(throws: BridgeFailure.self) {
                try job.register(.retry, verify: {}, readStatus: { .notFound }) { Issue.record("Live owner") }
            }
            #expect(job.preference.choice == .on)
        }
    }
}
