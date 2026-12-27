import SwiftUI

extension WorkspaceSearchHit {
    var label: String {
        switch kind {
        case "message": speaker == agentName ? speaker : "\(speaker) · \(agentName)"
        case "session": "Session"
        case "agent": "Agent"
        case "task", "task_id": "Task · \(agentName)"
        case "decision": "Your answer · \(agentName)"
        case "permission", "application": "Approval · \(agentName)"
        case "progress": "Update · \(agentName)"
        default: "\(kind.capitalized) · \(agentName)"
        }
    }

    var icon: String {
        switch kind {
        case "session": "history"
        case "agent": "user"
        case "question": "circle-help"
        case "permission", "application": "shield-check"
        case "task", "task_id": "list-checks"
        case "decision", "reply": "reply"
        case "result", "delivery": "circle-check"
        case "progress": "activity"
        case "failed", "blocked": "circle-alert"
        default: "message-square"
        }
    }

    var context: String {
        [projectName, kind == "session" ? nil : sessionTitle].compactMap { $0 }.joined(separator: " · ")
    }

    var date: String? {
        guard let date = timestampMs.flatMap(AgentEventTime.date) else { return nil }
        return Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .omitted)
    }

    func highlighting(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        if let range = value.range(of: matched) {
            value[range][AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color.yellow.opacity(0.32)
            value[range][AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self] = .stronglyEmphasized
        }
        return value
    }

    var snippet: String {
        (prefix + matched + suffix).map { $0.isNewline || $0.isWhitespace ? " " : String($0) }.joined()
    }
}

// SwiftUI can leave a reused lazy row out of the Mac accessibility tree
// when a search reduces the list to one result. Both scopes keep their
// field outside this switch so crossing the threshold never resets focus.
struct WorkspaceFinderRows<Content: View>: View {
    let count: Int
    @ViewBuilder var content: () -> Content

    var body: some View {
        if count > 100 {
            LazyVStack(alignment: .leading, spacing: 4, content: content)
        } else {
            VStack(alignment: .leading, spacing: 4, content: content)
        }
    }
}

struct WorkspaceSearchResults: View {
    let search: WorkspaceSearch
    let selectedID: String?
    let choose: (WorkspaceSearchHit) -> Void
    let retry: () -> Void
    let loadMore: () -> Void

    var body: some View {
        WorkspaceFinderRows(count: search.rows.count) {
            if search.query.isEmpty {
                notice("Find messages, tasks and decisions across sessions.")
            } else if search.rows.isEmpty && search.problem == nil && !search.loading {
                notice("No matches in saved sessions.")
            }
            if let problem = search.problem {
                HStack {
                    Text(verbatim: problem).foregroundStyle(AstraStyle.muted)
                    Spacer()
                    Button("Retry", action: retry).buttonStyle(AstraButtonStyle())
                }
                .padding(.horizontal, 8)
            }
            ForEach(search.rows) { hit in
                Button { choose(hit) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        AstraIcon(hit.icon, size: 15).foregroundStyle(AstraStyle.muted)
                            .frame(width: 22, height: 18)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(verbatim: hit.label).font(.astra(.callout, weight: .medium)).lineLimit(1)
                                Spacer(minLength: 0)
                                if let date = hit.date {
                                    Text(verbatim: date).font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                                }
                            }
                            Text(hit.highlighting(hit.snippet)).lineLimit(2).truncationMode(.middle)
                                .fixedSize(horizontal: false, vertical: true)
                            if !hit.context.isEmpty {
                                Text(verbatim: hit.context).font(.astra(.caption))
                                    .foregroundStyle(AstraStyle.muted).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .multilineTextAlignment(.leading).padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .astraSelection(selectedID == hit.id)
                .accessibilityLabel(Text(verbatim: hit.snippet))
                .accessibilityValue(Text(verbatim: [hit.label, hit.context, hit.date].compactMap { $0 }.joined(separator: ", ")))
                .accessibilityAddTraits(selectedID == hit.id ? .isSelected : [])
                .accessibilityIdentifier("orbit-search-hit-" + hit.id)
                .id(hit.id)
            }
            if search.loading || search.opening {
                AstraRefreshIndicator(refreshing: true, label: search.opening ? "Opening result" : "Searching sessions")
                    .frame(maxWidth: .infinity).padding(10)
            } else if search.problem == nil {
                if search.partial { notice("Some records are unavailable.") }
                if search.more != nil {
                    Button("Show more results", action: loadMore)
                        .buttonStyle(AstraButtonStyle()).accessibilityIdentifier("orbit-search-more")
                        .frame(maxWidth: .infinity).padding(6)
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
        .disabled(search.opening)
    }

    private func notice(_ text: String) -> some View {
        Text(verbatim: text).foregroundStyle(AstraStyle.muted)
            .frame(maxWidth: .infinity).padding(.top, 30)
    }
}

/// Keep an exact, read-only source separate from editable chat history. A
/// clipped message can still be read without injecting a row into the composer.
struct WorkspaceSearchSource: View {
    let detail: WorkspaceSearchDetail
    let close: () -> Void

    @State private var expanded = false

    // Start at the match even in a very long, clipped source. Earlier text
    // remains available locally and never enters the current transcript.
    private var text: String {
        guard !expanded, let range = detail.text.range(of: detail.hit.matched) else { return detail.text }
        let leading = detail.text[..<range.lowerBound]
        guard leading.count > 480 else { return detail.text }
        return "…" + leading.suffix(240) + detail.text[range.lowerBound...]
    }

    var body: some View {
        let hit = detail.hit
        AstraScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    AstraLabel(hit.label, icon: hit.icon).font(.astra(.headline))
                    Spacer()
                    Button("Show \(detail.tab.rawValue.lowercased())", action: close)
                        .buttonStyle(AstraButtonStyle())
                }
                Text(verbatim: [hit.context, hit.date].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(AstraStyle.muted)
                Divider()
                if let question = detail.relatedText, hit.kind == "decision" {
                    AgentDisclosure(text: question, subject: "question").foregroundStyle(AstraStyle.muted)
                }
                if detail.truncated {
                    Text("Excerpt from a longer record").font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                }
                if text != detail.text {
                    Button("Show preceding text") { expanded = true }.buttonStyle(.link)
                }
                Text(hit.highlighting(text)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("orbit-search-detail")
                if let answer = detail.relatedText, hit.kind == "question" {
                    Text("Your answer").font(.astra(.subheadline, weight: .medium))
                    AgentDisclosure(text: answer, subject: "answer")
                }
            }
            .frame(maxWidth: 720, alignment: .leading).padding(24)
            .frame(maxWidth: .infinity)
        }
    }
}
