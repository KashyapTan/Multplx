import SwiftUI

enum PullAction: Equatable, Sendable {
    case approve(String), update, merge(String)

    var title: String {
        switch self {
        case .approve: "Approve"
        case .update: "Update branch"
        case .merge: "Merge"
        }
    }
}

struct PullReviewPanel: View {
    let details: GitHubPullDetails
    let login: String?
    let perform: ((PullAction) async throws -> Void)?
    @State private var prompt: PullAction?
    @State private var note = ""
    @State private var method = "squash"
    @State private var submitting = false
    @State private var notice: String?
    @State private var showAll = false
    private var summary: GitHubPullSummary { details.summary }
    private var checks: [String] { details.snapshot.checks + details.snapshot.statuses }
    private var failed: Bool { checks.contains { Self.signal($0) == .failed } }
    private var pending: Bool { checks.contains { Self.signal($0) == .pending } }
    private var ready: Bool { !failed && !pending && details.mergeable == true && details.mergeState == "clean" && !summary.draft }
    private var canMerge: Bool {
        ready
            && !details.methods.isEmpty && details.canPush != false
    }

    private enum Signal {
        case passed, failed, skipped, pending, comment
        var symbol: String {
            switch self {
            case .passed: "checkmark.circle.fill"
            case .failed: "xmark.circle.fill"
            case .skipped: "minus.circle"
            case .pending: "clock"
            case .comment: "text.bubble"
            }
        }
        var color: Color {
            switch self {
            case .passed: .green
            case .failed: .red
            case .pending: .orange
            default: AstraStyle.muted
            }
        }
    }
    private static func signal(_ item: String) -> Signal {
        switch item.components(separatedBy: " · ").last?.lowercased() {
        case "success", "approved": .passed
        case "skipped", "neutral": .skipped
        case "cancelled", "failure", "error", "changes_requested", "timed_out", "action_required", "startup_failure", "stale": .failed
        case "commented", "dismissed": .comment
        default: .pending
        }
    }
    private var readiness: String {
        if summary.draft { return "Draft pull request" }
        switch details.mergeState {
        case "behind": return "Branch behind " + summary.destination
        case "dirty": return "Conflicts to resolve"
        case "blocked": return "Merge blocked"
        default: break
        }
        if failed { return "Checks need attention" }
        if pending { return "Checks in progress" }
        return ready ? "Ready to merge" : "Merge status pending"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if summary.state == .open {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: ready ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(ready ? Color.green : AstraStyle.muted)
                        Text(verbatim: readiness).font(.astra(size: 13, weight: .semibold))
                    }
                    if perform != nil {
                        HStack(spacing: 8) {
                            Button { present(.approve("")) } label: {
                                Label("Approve", systemImage: "checkmark").frame(maxWidth: .infinity)
                            }
                                .buttonStyle(AstraButtonStyle())
                                .disabled(login?.lowercased() == summary.author.lowercased())
                            Button { present(.merge(method)) } label: {
                                Label("Merge", systemImage: "arrow.triangle.merge").frame(maxWidth: .infinity)
                            }
                                .buttonStyle(AstraButtonStyle(primary: true)).disabled(!canMerge)
                            if submitting { ProgressView().controlSize(.small) }
                        }
                        if details.mergeState == "behind" || details.mergeState == "unknown" {
                            Button("Update branch") { present(.update) }
                                .astraButtonStyle(.link).disabled(details.canPush == false)
                        }
                    }
                    if let notice { Text(verbatim: notice).font(.astra(.caption)).foregroundStyle(.secondary) }
                }
                .disabled(submitting)
                .frame(maxWidth: .infinity, alignment: .leading)
                .sheet(isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } })) {
                    if let prompt { confirmation(prompt) }
                }
            }
            if !checks.isEmpty { checkList }
            if !details.snapshot.reviews.isEmpty { reviews }
        }
        .font(.astra(size: 13))
    }

    private var checkList: some View {
        let count = checks.filter { Self.signal($0) == .passed }.count
        let ordered = checks.filter { [.failed, .pending].contains(Self.signal($0)) }
            + checks.filter { ![.failed, .pending].contains(Self.signal($0)) }
        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Checks").font(.astra(size: 13, weight: .semibold))
                Spacer()
                Text("\(count)/\(checks.count) passed").foregroundStyle(.secondary).font(.astra(.caption))
            }
            HStack(spacing: 2) {
                ForEach(ordered.indices, id: \.self) { i in Capsule().fill(Self.signal(ordered[i]).color).frame(height: 3) }
            }.accessibilityHidden(true)
            ForEach(Array(ordered.indices.prefix(showAll ? ordered.count : 5)), id: \.self) { index in
                let item = ordered[index]
                let parts = item.components(separatedBy: " · ")
                HStack(spacing: 8) {
                    let signal = Self.signal(item)
                    Image(systemName: signal.symbol).foregroundStyle(signal.color)
                    Text(verbatim: parts.count > 1 ? parts.dropLast().joined(separator: " · ") : item)
                        .lineLimit(1).truncationMode(.middle)
                }.help(item).accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: item))
            }
            if checks.count > 5 {
                Button(showAll ? "Show fewer" : "Show all \(checks.count) checks") { showAll.toggle() }
                    .astraButtonStyle(.plain).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reviews: some View {
        let reviews = details.snapshot.reviews
        return VStack(alignment: .leading, spacing: 10) {
            Text("Reviews").font(.astra(size: 13, weight: .semibold))
            ForEach(reviews.indices, id: \.self) { i in
                let review = reviews[i]
                let signal = Self.signal(review.state)
                HStack {
                    Image(systemName: signal.symbol).foregroundStyle(signal.color)
                    Text(verbatim: review.name).lineLimit(1)
                    Spacer()
                    Text(verbatim: review.commit == summary.sha ? review.state.lowercased().replacingOccurrences(of: "_", with: " ") : "Earlier")
                        .font(.astra(.caption)).foregroundStyle(.secondary)
                }
                .help(review.state + " · " + (review.commit ?? "Unknown revision"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: review.name + " · " + review.state.lowercased().replacingOccurrences(of: "_", with: " ")
                    + (review.commit == summary.sha ? "" : " · older commit")))
            }
        }
    }

    private func present(_ action: PullAction) {
        note = ""
        notice = nil
        method = details.methods.first ?? "merge"
        prompt = action
    }

    private func confirmation(_ action: PullAction) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(action.title).font(.astra(.title2, weight: .semibold))
            Text(verbatim: summary.pull.displayName).font(.astra(.callout)).foregroundStyle(.secondary)
            if let login { Text(verbatim: "@\(login) · \(summary.sha.prefix(8))").foregroundStyle(.secondary) }
            switch action {
            case .approve:
                TextField("Optional review comment", text: $note, axis: .vertical)
                    .lineLimit(3...8).textFieldStyle(.plain).padding(10).astraCard().astraKeyboardFocus()
            case .merge:
                Text(verbatim: "\(summary.source) → \(summary.destination)")
                Picker("Method", selection: $method) {
                    ForEach(details.methods, id: \.self) { Text($0.capitalized).tag($0) }
                }.astraKeyboardFocus()
            case .update:
                Text(verbatim: "Merge \(summary.destination) into \(summary.source)?")
            }
            HStack {
                Spacer()
                Button("Cancel") { prompt = nil }.buttonStyle(AstraButtonStyle()).keyboardShortcut(.cancelAction)
                Button(action.title) {
                    guard let perform, !submitting else { return }
                    let request: PullAction
                    switch action {
                    case .approve: request = .approve(note)
                    case .merge: request = .merge(method)
                    case .update: request = .update
                    }
                    prompt = nil
                    submitting = true
                    Task {
                        defer { submitting = false }
                        do {
                            try await perform(request)
                            notice = "Submitted to GitHub"
                        } catch { notice = error.localizedDescription }
                    }
                }.buttonStyle(AstraButtonStyle(primary: true)).disabled(note.utf8.count > 16_384)
            }
        }.padding(24).frame(width: 400)
    }
}
