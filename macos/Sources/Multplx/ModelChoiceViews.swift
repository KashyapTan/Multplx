import SwiftUI

extension ChatHarness {
    var settingsName: String { self == .cursor ? packageName : displayName }
}

extension ModelChoice {
    /// Native provider catalogs supply opaque model IDs. Keep punctuation and
    /// case intact so two IDs cannot collapse into the same display string.
    var modelLabel: String { harness.settingsName + " · " + model }
}

/// Size each choice to its catalog name, moving whole buttons onto a new
/// line. Only a name wider than a full line wraps within its button.
private struct ModelButtonLayout: Layout {
    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bottom: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y = bottom + 6
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x = frame.maxX + 6
            bottom = max(bottom, frame.maxY)
            return frame
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 432
        let height = arrange(width: width, subviews: subviews).map(\.maxY).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct ModelChoiceGroups: View {
    let role: ModelRole
    let options: [ModelEditor.ProviderOption]
    let choice: ModelChoice?
    let select: (ModelChoice?, NativeProviderInfo?) -> Void
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !search.isEmpty || options.reduce(0, { $0 + $1.models.count }) > 18 {
                TextField("Filter models", text: $search)
                    .font(.astra(.body)).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("models-filter")
            }
            if role != .current {
                chip(role.automatic, selected: choice == nil) { select(nil, nil) }
                    .accessibilityIdentifier("models-automatic")
            }
            ForEach(options) { option in
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        ProviderMark(provider: option.id)
                        Text(option.id.settingsName).font(SettingsLayout.rowFont.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                    }
                    if let info = option.info, !option.models.isEmpty {
                        buttons(for: option, info: info)
                    } else {
                        Text(verbatim: option.unavailable)
                            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                            .accessibilityIdentifier("models-unavailable-" + option.id.rawValue)
                    }
                }
            }
        }
    }

    @ViewBuilder private func buttons(for option: ModelEditor.ProviderOption, info: NativeProviderInfo) -> some View {
        let matches = search.isEmpty || option.id.settingsName.localizedCaseInsensitiveContains(search)
            ? option.models : option.models.filter { $0.localizedCaseInsensitiveContains(search) }
        let items = ForEach(matches, id: \.self) { model in
            let sameProvider = choice?.harness == option.id
            chip(model, selected: sameProvider && choice?.model == model) {
                let next = sameProvider ? choice?.selecting(model, in: info) : nil
                select(next ?? ModelChoice(harness: option.id, model: model), info)
            }
            .accessibilityIdentifier("models-choice-" + option.id.rawValue + "-" + model)
        }
        if matches.isEmpty {
            Text("No matching models").font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        } else if matches.count > 36 {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 126), spacing: 6, alignment: .leading)], spacing: 6) { items }
        } else {
            ModelButtonLayout { items }
        }
    }

    private func chip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if selected { AstraIcon("check", size: 13) }
                Text(verbatim: label).font(SettingsLayout.secondaryFont.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10).padding(.vertical, 5).frame(minHeight: 30)
            .background(selected ? AstraStyle.selection : AstraStyle.card, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? AstraStyle.muted : AstraStyle.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(false)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(Text(verbatim: label))
    }
}
