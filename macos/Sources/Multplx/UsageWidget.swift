import SwiftUI

@MainActor struct UsageWidget: View {
    let context: WidgetContext
    @State private var choice: UsageWidgetReading.Choice?

    var body: some View {
        let host = context.workspace.host
        if let snapshot = host.snapshot, context.snapshot.home == host.home.path {
            UsageWidgetContent(context: context, snapshot: snapshot, connections: context.workspace.providerConnections,
                               choice: $choice)
                .id(snapshot.ownerID)
        } else {
            Text("Usage unavailable").foregroundStyle(.secondary)
        }
    }
}

@MainActor private struct UsageWidgetContent: View {
    let context: WidgetContext
    let snapshot: NativeHostSnapshot
    @ObservedObject var connections: ProviderConnections
    @State private var selection: ChatHarness?
    @Binding var choice: UsageWidgetReading.Choice?
    @State private var previous: UsageWidgetAccount?
    @State private var lastExpiry = Date.distantPast

    private var stale: Bool { context.stale || !context.workspace.host.hasLiveSnapshot }

    var body: some View {
        let now = max(lastExpiry, .now)
        let provider = choice?.provider ?? selection ?? snapshot.main.flatMap { ChatHarness(rawValue: $0.provider) } ?? .codex
        let reading = UsageWidgetReading(snapshot: snapshot, selection: provider, choice: choice, previous: previous,
                                         stale: stale, checking: connections.refreshingUsage == provider,
                                         failure: connections.usageMessage(provider), now: now)
        Group {
            if context.collapsed {
                ViewThatFits(in: .horizontal) {
                    Text(reading.summary).fixedSize()
                    Text(reading.compactSummary).lineLimit(1)
                }.accessibilityLabel(reading.spokenSummary)
            } else {
                AstraScrollView {
                    let agent = reading.conversation
                    VStack(alignment: .leading, spacing: context.compact ? 7 : 12) {
                        if !reading.conversations.isEmpty, context.size.width >= 170 {
                            HStack(spacing: 6) {
                                providerMenu(reading)
                                conversationMenu(reading)
                            }
                        } else {
                            providerMenu(reading)
                            if !reading.conversations.isEmpty { conversationMenu(reading) }
                        }
                        if let agent {
                            conversation(agent)
                        } else {
                            Text(choice == nil ? "No conversation yet" : "Selected conversation unavailable")
                                .foregroundStyle(.secondary)
                        }
                        quota(reading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(context.compact ? .astra(.caption) : .astra(.callout))
            }
        }
        .onChange(of: UsageWidgetAccount(snapshot, provider: provider), initial: true) { _, account in
            previous = account?.retaining(previous)
        }
        // One invalidation at the earlier of expiry and reset. No account
        // refresh, history scan or recurring timer on the user's behalf.
        .task(id: reading.expiry) {
            guard let expiry = reading.expiry else { return }
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { lastExpiry = expiry }
        }
    }

    private func providerMenu(_ reading: UsageWidgetReading) -> some View {
        Menu {
            ForEach(ChatHarness.allCases) { harness in
                Button { selection = harness; choice = nil } label: {
                    ProviderMenuLabel(title: harness.displayName, product: ProviderProduct(harness))
                }
            }
        } label: {
            HStack(spacing: 5) {
                ProviderMark(provider: reading.provider, size: 12)
                Text(reading.provider.displayName).lineLimit(1).fontWeight(.medium)
                AstraIcon("chevron-down", size: 9)
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Select provider, \(reading.spokenSummary)")
        .help("Choose a provider to see reported limits")
        .accessibilityIdentifier("widget-usage-provider")
    }

    private func conversationMenu(_ reading: UsageWidgetReading) -> some View {
        let labels = reading.conversationLabels
        let name = reading.conversation.flatMap { labels[$0.id] }
        return Menu {
            ForEach(reading.conversations) { item in
                Button(labels[item.id] ?? item.name) { choice = reading.choice(for: item) }
            }
        } label: {
            HStack(spacing: 5) {
                Text(name ?? "Choose chat").lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                AstraIcon("chevron-down", size: 9)
            }
        }
        // The native borderless menu strips the supplied accessibility
        // identifier and selection label in a scroll view.
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel(name.map { "Select conversation, \($0)" } ?? "Select conversation")
        .help(name.map { "Choose a conversation. Currently showing \($0)." } ?? "Choose a conversation")
        .accessibilityIdentifier("widget-usage-conversation")
    }

    @ViewBuilder private func conversation(_ agent: NativeAgent) -> some View {
        if stale { Text("Cached conversation").foregroundStyle(.secondary) }
        if let usage = agent.usage {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    token("Input", count: usage.inputTokens)
                    token("Output", count: usage.outputTokens)
                }
                VStack(alignment: .leading, spacing: 6) {
                    token("Input", count: usage.inputTokens)
                    token("Output", count: usage.outputTokens)
                }
            }
        } else {
            Text("Token counts unavailable").foregroundStyle(.secondary)
        }
        if context.expanded || context.size.height >= 165 {
            if let model = agent.actualModel, !model.isEmpty {
                Text(model).textSelection(.enabled).accessibilityLabel("Model, \(model)")
            } else if let request = agent.requestedModel, !request.isEmpty {
                Text("Requested \(request)").textSelection(.enabled)
            }
        }
    }

    private func token(_ direction: String, count: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(count.formatted()).font(.astra(size: context.compact ? 16 : 20, weight: .medium))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            Text(direction + " tokens").font(.astra(.caption)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Last reported \(direction.lowercased()) tokens, \(count.formatted())")
        .help("Last reported \(direction.lowercased()) tokens for this conversation")
    }

    @ViewBuilder private func quota(_ reading: UsageWidgetReading) -> some View {
        let quota = reading.quota
        let detail = context.expanded || context.size.height >= 165
        if quota.status == .checking {
            Text("Checking limits…").foregroundStyle(.secondary)
        } else if case .observed(false) = quota.status, !reading.cached {
            Text(quota.title)
        } else if quota.windows.isEmpty || quota.details?.balance != nil {
            Text(reading.summary).foregroundStyle(.secondary)
        }
        if !quota.windows.isEmpty, let observed = quota.observedAt, reading.cached || detail {
            Text("\(reading.cached ? "Cached" : "Observed") \(observed.formatted(date: .abbreviated, time: .shortened))")
                .font(.astra(.caption)).foregroundStyle(.secondary)
        }
        ForEach(quota.windows.indices, id: \.self) { index in
            let window = quota.windows[index]
            let reset = window.reset.map { " resets " + $0.formatted(date: .abbreviated, time: .shortened) }
            VStack(alignment: .leading, spacing: 3) {
                if let value = window.used {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text(window.name).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(value)% used").monospacedDigit()
                        }
                        Text("\(window.name)\n\(value)% used").monospacedDigit()
                    }
                    if detail {
                        ProgressView(value: Double(value), total: 100).progressViewStyle(.linear)
                            .tint(reading.cached ? .secondary : .accentColor)
                            .accessibilityHidden(true)
                    }
                } else {
                    Text("\(window.name) usage unavailable")
                }
                if detail {
                    Text(reset.map { "Window" + $0 } ?? "Reset unavailable").font(.astra(.caption)).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint(window.name + (reset ?? " reset unavailable"))
            .help(window.name + (reset ?? " reset unavailable"))
        }
    }
}
