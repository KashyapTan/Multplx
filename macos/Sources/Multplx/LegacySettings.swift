import AppKit
import SwiftUI
#if canImport(HostBridge)
import HostBridge
#endif

struct LegacyPreview: Codable, Sendable {
    let path, digest: String
    let homes, projects, tasks, files: Int
    let blockers, records: [String]
    let canImport: Bool

    enum CodingKeys: String, CodingKey {
        case path, digest, homes, projects, tasks, files, blockers, records
        case canImport = "can_import"
    }

    var eligible: Bool { canImport && blockers.isEmpty && LegacyAction.valid(digest) }

    // A failed startup must not create a new workspace just to inspect an older one.
    static func inspect(_ path: String) throws -> Self {
        #if canImport(HostBridge)
        try BundleManifest.verify()
        let child = Process()
        let pipe = Pipe()
        child.executableURL = Bundle.main.bundleURL.appending(path: "Contents/MacOS/multplx-host")
        child.arguments = ["--inspect-legacy", path]
        child.environment = ["LANG": "en_US.UTF-8"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = FileHandle.nullDevice
        try child.run()
        var data = Data()
        while let block = try pipe.fileHandleForReading.read(upToCount: 65536), !block.isEmpty {
            data.append(block)
            guard data.count <= NativeFrame.byteLimit else {
                try pipe.fileHandleForReading.close()
                throw NativeHostError.tooLarge
            }
        }
        child.waitUntilExit()
        guard child.terminationStatus == 0,
              let preview = try? JSONDecoder().decode(Self.self, from: data),
              preview.path == path else {
            throw NativeHostError(code: "inspection_failed", message:
                "Couldn’t verify this folder. Locate the original folder on its original disk and check read access.")
        }
        return preview
        #else
        throw NativeHostError(code: "inspector_missing", message: "Open a verified copy of Multplx to inspect this folder.")
        #endif
    }
}

struct LegacyAction: Encodable, Sendable {
    let kind: String
    var path: String?
    var digest: String?

    static func valid(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: LegacyAction
    }

    struct Status: Decodable, Sendable {
        let digest, status, message: String
    }

    struct Reply: Decodable, Sendable {
        let value: Status
    }

    @MainActor
    func perform(_ host: NativeHostStore, target: NativeTarget?) async throws -> Status {
        guard host.isReady, let target, target == host.snapshot?.main?.target,
              let digest, Self.valid(digest) else {
            throw NativeHostError.stale
        }
        if kind != "legacy_status" {
            let receipt: NativeReceipt = try await host.request("settings", Request(target: target, action: self))
            guard ["saved", "completed"].contains(receipt.status) else {
                throw NativeHostError(code: receipt.status, message: receipt.message)
            }
        }
        guard host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        let reply: Reply = try await host.request("settings",
            Request(target: target, action: Self(kind: "legacy_status", digest: digest)))
        guard reply.value.digest == digest else { throw NativeHostError.invalidFrame }
        return reply.value
    }
}

@MainActor
struct LegacySettings: View {
    let host: NativeHostStore
    @State private var preview: LegacyPreview?
    @State private var status: LegacyAction.Status?
    @State private var message = ""
    @State private var busy = false
    @State private var archiveID = ""
    @State private var confirm = false
    @State private var proposed: LegacyAction?
    @State private var selected: NativeTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                AstraLabel("Earlier workspaces", icon: "archive").font(.headline).accessibilityAddTraits(.isHeader)
                AstraInfoButton("About archived history", detail: "Inspection leaves the original folder unchanged. Archived history stays separate. No work resumes.")
            }
            HStack {
                Button(preview == nil ? "Inspect read-only…" : "Locate original…", action: choose)
                if let preview { AstraIconButton("Export report…", icon: "export") { export(preview) } }
                if busy { ProgressView().controlSize(.small) }
            }
            if let preview {
                Text(preview.path).textSelection(.enabled)
                Text("\(preview.homes) homes · \(preview.projects) projects · \(preview.tasks) tasks · \(preview.files) records")
                ForEach(preview.blockers.prefix(6), id: \.self) { reason in
                    AstraLabel(reason, icon: "triangle-alert")
                }
                AstraDisclosure("Review recovery") {
                    VStack(alignment: .leading) {
                        ForEach(Array(preview.records.prefix(20).enumerated()), id: \.offset) { _, record in
                            Text(verbatim: record).textSelection(.enabled)
                        }
                        if preview.records.count > 20 || preview.blockers.count > 6 {
                            Text("Export the report to see the remaining details.")
                        }
                    }
                }
                if preview.eligible && host.hasLiveSnapshot && status?.status != "archived" {
                    Button("Archive history…") {
                        proposed = LegacyAction(kind: "import_legacy", path: preview.path, digest: preview.digest)
                        selected = host.snapshot?.main?.target
                        confirm = true
                    }
                }
            }
            if host.hasLiveSnapshot {
                AstraDisclosure("Find an archive") {
                    HStack {
                        TextField("Archive ID from report", text: $archiveID)
                            .onChange(of: archiveID) { _, id in if status?.digest != id { status = nil } }
                        Button("Check archive") {
                            run(.init(kind: "legacy_status", digest: archiveID), target: host.snapshot?.main?.target)
                        }
                        .disabled(!LegacyAction.valid(archiveID))
                    }.padding(.top, 8)
                }.accessibilityIdentifier("settings-archive-lookup")
                if let status, status.digest == archiveID {
                    Text(status.message)
                    if status.status == "archived" {
                        Button("Undo archive…") {
                            proposed = .init(kind: "rollback_legacy", digest: archiveID)
                            selected = host.snapshot?.main?.target
                            confirm = true
                        }
                    }
                }
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
        }
        .disabled(busy)
        .confirmationDialog("Confirm history change", isPresented: $confirm, presenting: proposed) { action in
            Button(action.kind == "import_legacy" ? "Save private copy" : "Undo archive") { run(action, target: selected) }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.kind == "import_legacy"
                ? "Copy the inspected history into this workspace’s private archive? The original stays unchanged."
                : "Withdraw this archive from use? The backup and original will be retained.")
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.showsHiddenFiles = true
        panel.message = "Select a workspace or a backup folder inside state/.migration-backups. Only historical backup records can be archived."
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        busy = true
        preview = nil
        message = ""
        status = nil
        archiveID = ""
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached { try LegacyPreview.inspect(path) }.value
                preview = result
                archiveID = result.digest
            } catch { message = error.localizedDescription }
        }
    }

    private func run(_ action: LegacyAction, target: NativeTarget?) {
        busy = true
        message = ""
        status = nil
        archiveID = action.digest ?? ""
        Task {
            defer { busy = false }
            do { status = try await action.perform(host, target: target) }
            catch { message = error.localizedDescription + " Check archive status before trying again." }
        }
    }

    private func export(_ preview: LegacyPreview) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Workspace recovery.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(preview).write(to: url, options: .withoutOverwriting)
            message = "Saved the inspection report. The report contains paths and record names."
        } catch { message = error.localizedDescription }
    }
}
