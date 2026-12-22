import SwiftUI
import UniformTypeIdentifiers

struct HistoryImportButton: View {
    let workspace: Workspace
    @State private var model: HistoryImportModel?

    var body: some View {
        Button {
            if let target = ExtensionSettings.current(workspace.host) {
                model = HistoryImportModel(host: workspace.host, target: target)
            }
        } label: { AstraLabel("Imported chats…", icon: "history") }
        .disabled(ExtensionSettings.current(workspace.host) == nil)
        .accessibilityIdentifier("history-import-open")
        .sheet(item: $model) { HistorySheet(model: $0, historyHome: Self.historyHome(workspace)) }
    }

    static func historyHome(_ workspace: Workspace) -> URL? {
        #if MULTPLX_UI_TESTS
        guard let profile = NativeUITestHome.libraryProfile(for: workspace.host.home) else { return nil }
        return URL(fileURLWithPath: profile, isDirectory: true)
        #else
        return FileManager.default.homeDirectoryForCurrentUser
        #endif
    }
}

struct HistorySheet: View {
    @Bindable var model: HistoryImportModel
    let historyHome: URL?
    var pasteboard: NSPasteboard = .general
    @Environment(\.dismiss) private var dismiss
    @State private var panel: NSOpenPanel?
    @State private var confirming = false

    private var transcriptFolder: URL? {
        guard let folder = model.folderHint else { return nil }
        return historyHome?.appending(path: folder)
    }

    private func choose() {
        guard panel == nil, historyHome != nil else { return }
        let picker = NSOpenPanel()
        picker.title = "Review local chats"
        picker.message = "Select up to 16 JSONL files. Multplx reads only your selection. Check for sensitive text before importing."
        picker.prompt = "Review"
        picker.allowsMultipleSelection = true
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        if let transcriptFolder { picker.directoryURL = transcriptFolder }
        if let type = UTType(filenameExtension: "jsonl") { picker.allowedContentTypes = [type] }
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            if response == .OK {
                let files = picker.urls
                Task { await model.review(files) }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(model.reviewing ? "Review chats" : "Imported chats").font(.title2.bold())
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if !model.reviewing {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("history-done")
                }
            }
            if model.reviewing {
                AstraLabel("Select chats to keep. Check for secrets the filter missed.", icon: "shield-check")
                Text("Multplx saves read-only copies here. Chats won’t resume.")
                    .font(.callout).foregroundStyle(AstraStyle.muted)
            } else {
                controls
            }
            if let status = model.status {
                AstraScrollView {
                    Text(verbatim: status).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 50).scrollBounceBehavior(.basedOnSize)
            }
            HStack(spacing: 0) {
                sidebar.frame(width: 230)
                Divider()
                reader.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .astraCard()
            .disabled(model.busy || !model.current)
            footer
        }
        .padding(22).frame(width: 750, height: 525)
        .background(AstraStyle.base)
        .interactiveDismissDisabled(model.busy)
        .onAppear { Task { await model.refresh() } }
        .onDisappear {
            let previous = panel
            panel = nil
            previous?.cancel(nil)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Import from", selection: $model.provider) {
                    ForEach(ChatHarness.allCases) { Text(LibraryAudience.label($0.rawValue)).tag($0) }
                }.pickerStyle(.segmented).accessibilityIdentifier("history-provider")
                Button("Choose files…", action: choose)
                    .buttonStyle(AstraButtonStyle(primary: true)).accessibilityIdentifier("history-choose")
            }
            .disabled(!model.current || model.busy || panel != nil)
            HStack(spacing: 6) {
                Text(model.provider == .cursor
                     ? "JSONL or saved stream-json files. Databases aren’t supported."
                     : "Multplx reads only the JSONL files you select.")
                if let transcriptFolder {
                    Spacer(minLength: 4)
                    Text("Transcript folder")
                    WorkspacePathButton(path: transcriptFolder.path, actionLabel: "Copy transcript folder path",
                                        pasteboard: pasteboard)
                }
            }.font(.callout).foregroundStyle(AstraStyle.muted)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.reviewing {
                HStack {
                    TextField("Search chats", text: $model.search)
                        .textFieldStyle(.plain).accessibilityIdentifier("history-search")
                        .onSubmit { Task { await model.refresh() } }
                    AstraIconButton("Search chats", icon: "search") { Task { await model.refresh() } }
                }.padding(.leading, 9).padding(.trailing, 3).frame(minHeight: 36).astraCard()
            }
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if model.reviewing {
                        ForEach(Array(model.choices.enumerated()), id: \.element.preview.digest) { index, item in
                            HStack {
                                Toggle("Include \(item.url.lastPathComponent)", isOn: Binding(
                                    get: { item.selected },
                                    set: { selected in
                                        guard let i = model.choices.firstIndex(where: {
                                            $0.preview.digest == item.preview.digest
                                        }) else { return }
                                        model.choices[i].selected = selected
                                    }))
                                    .labelsHidden().toggleStyle(.checkbox)
                                    .accessibilityIdentifier("history-select-\(index)")
                                row(item.preview.digest, item.url.lastPathComponent,
                                    item.preview.chat.projectLabel)
                            }
                        }
                    } else {
                        ForEach(model.rows, id: \.digest) { chat in
                            row(chat.digest, chat.title, LibraryAudience.label(chat.provider.rawValue))
                        }
                    }
                }
            }
        }.padding(10)
    }

    private func row(_ id: String, _ title: String, _ detail: String) -> some View {
        Button { Task { await model.open(id) } } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                Text(verbatim: detail).font(.caption).foregroundStyle(AstraStyle.muted).lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(9).frame(maxWidth: .infinity, alignment: .leading)
            .background(model.active == id ? AstraStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var reader: some View {
        if let chat = model.transcript {
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(LibraryAudience.label(chat.provider.rawValue)).font(.headline)
                        HStack(spacing: 6) {
                            Text(verbatim: chat.projectLabel)
                            if let path = chat.projectPath {
                                WorkspacePathButton(path: path, actionLabel: "Copy chat project path",
                                                    pasteboard: pasteboard)
                            }
                        }
                        if let source = model.source {
                            HStack(spacing: 6) {
                                Text("Source file")
                                WorkspacePathButton(path: source.path, actionLabel: "Copy source file path",
                                                    pasteboard: pasteboard, showsReviewButton: true)
                            }
                        }
                    }.font(.callout).foregroundStyle(AstraStyle.muted)
                    Divider()
                    ForEach(chat.messages.indices, id: \.self) { index in
                        let message = chat.messages[index]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message.user ? "You" : "Assistant").font(.callout.bold())
                            Text(verbatim: message.text).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }.textSelection(.enabled).padding(16)
            }.id(model.active)
        } else if !model.busy {
            Text(model.search.isEmpty ? "Choose files to review your first chat." : "No matching chats.")
                .foregroundStyle(AstraStyle.muted)
        }
    }

    private var footer: some View {
        HStack {
            if !model.current {
                Text("The workspace changed. Reopen Imported chats.").foregroundStyle(AstraStyle.muted)
                Spacer()
                if model.reviewing { Button("Close") { dismiss() } }
            } else if model.reviewing {
                Button("Cancel") { Task { await model.refresh() } }.keyboardShortcut(.cancelAction)
                Spacer()
                Text("\(model.choices.filter(\.selected).count) selected")
                Button("Import selected") { Task { await model.save() } }
                    .buttonStyle(AstraButtonStyle(primary: true)).accessibilityIdentifier("history-save")
                    .disabled(!model.choices.contains(where: \.selected))
            } else {
                Text("Read-only copies stay in this workspace. Chats won’t resume.")
                    .font(.callout).foregroundStyle(AstraStyle.muted)
                Spacer()
                if model.removalNeedsCheck {
                    Button("Check removal") { Task { await model.refresh() } }
                        .accessibilityIdentifier("history-check-removal")
                } else if let digest = model.active {
                    AstraIconButton("Remove chat copy", icon: "trash") { confirming = true }
                        .accessibilityIdentifier("history-remove")
                        .alert("Remove this copy?", isPresented: $confirming) {
                            Button("Cancel", role: .cancel) {}
                            Button("Remove copy", role: .destructive) { Task { await model.remove(digest) } }
                        } message: { Text("The original transcript stays in place.") }
                }
            }
        }.disabled(model.busy)
    }
}
