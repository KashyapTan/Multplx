import SwiftUI

struct LibrarySource: View {
    let item: LibraryItem

    var body: some View {
        HStack(spacing: 7) {
            if let product = ProviderProduct(source: item.source) {
                ProviderMark(product: product, size: 14)
            } else {
                AstraIcon("folder", size: 14)
            }
            Text(verbatim: LibraryAudience.names(item.sources)).lineLimit(1)
        }
        .font(SettingsLayout.secondaryFont)
        .foregroundStyle(AstraStyle.muted)
        .help(item.originLabel)
    }
}

struct LibraryToolMark: View {
    let item: LibraryItem

    var body: some View {
        let symbol = switch item.kind {
        case "skill": "doc.text"
        case "mcp": item.isLocal ? "terminal" : "server.rack"
        case "plugin": "puzzlepiece.extension"
        case "app", "application": "square.grid.2x2"
        default: "wrench.and.screwdriver"
        }
        Image(systemName: symbol).font(.system(size: 14))
            .frame(width: 30, height: 30)
            .background(AstraStyle.selection, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}

struct LibraryColumns {
    let width: CGFloat
    var narrow: Bool { width < 530 }
    var source: CGFloat { max(108, width * 0.19) }
    var type: CGFloat { max(85, width * 0.16) }
}

struct LibraryTableHeader: View {
    let model: LibraryModel
    let columns: LibraryColumns

    var body: some View {
        let eligible = model.selectablePage
        let selected = eligible.filter { model.selected[$0.id] != nil }.count
        let all = selected > 0 && selected == eligible.count
        HStack(spacing: 12) {
            Button { model.selectPage(!all) } label: {
                Image(systemName: all ? "checkmark.square.fill" : selected > 0 ? "minus.square.fill" : "square")
                    .font(.system(size: 16)).frame(width: 20, height: 24)
            }
            .buttonStyle(.plain).disabled(eligible.isEmpty || model.searching || model.busy)
            .accessibilityLabel(all ? "Deselect all on page" : "Select all on page")
            .accessibilityValue("\(selected) of \(eligible.count) selected")
            .accessibilityIdentifier("library-page-selection")
            Text("Tool").frame(maxWidth: .infinity, alignment: .leading)
            if !columns.narrow {
                Text("Type").frame(width: columns.type, alignment: .leading)
                Text("Source").frame(width: columns.source, alignment: .leading)
            }
            Color.clear.frame(width: 26, height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.trailing, AstraScrollGutter.reserved.width)
        .frame(height: 38)
        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        .background(AstraStyle.rail, in: UnevenRoundedRectangle(topLeadingRadius: 9, topTrailingRadius: 9))
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct LibraryToolRow: View {
    let model: LibraryModel
    let id: String
    let columns: LibraryColumns
    let inspect: (LibraryItem) -> Void
    let manage: (LibraryItem) -> Void

    @State private var hovering = false

    var body: some View {
        if let item = model.item(id: id) {
            let identity = model.index.controlIdentity(item, projectID: model.projectID)
            let selected = model.selected[id] != nil
            let cached = model.catalog?.cachedIDs.contains(id) == true
            let status = cached ? "Cached · Waiting for verification" : item.status
            HStack(spacing: 12) {
                Group {
                    if model.showsCheckmark(item) && !cached {
                        Button { manage(item) } label: { AstraIcon("check") }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("library-available-" + identity.suffix)
                            .accessibilityLabel("Already available. Manage \(identity.label)")
                            .help("Already available. Manage access.")
                    } else {
                        Toggle(item.name, isOn: Binding(get: { selected }, set: { model.select(item, $0) }))
                            .toggleStyle(.checkbox).labelsHidden()
                            .disabled(!model.canSelect(item) || model.searching)
                            .accessibilityIdentifier("library-select-" + identity.suffix)
                            .accessibilityLabel("Select \(identity.label)")
                    }
                }.frame(width: 20)
                Button { inspect(item) } label: {
                    HStack(spacing: 12) {
                        if columns.width > 355 { LibraryToolMark(item: item) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.name).font(SettingsLayout.rowFont).lineLimit(1).truncationMode(.middle)
                            if columns.narrow {
                                Text(item.originLabel).font(.astra(.caption)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                            } else if cached || item.changed || item.blockedDestinations || item.authenticationState == .required {
                                Text(status).font(.astra(.caption)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if !columns.narrow {
                            HStack(spacing: 7) {
                                AstraIcon(item.kind == "mcp" ? "server" : "skill", size: 14)
                                Text(item.typeLabel).lineLimit(1)
                            }
                            .frame(width: columns.type, alignment: .leading)
                            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                            LibrarySource(item: item).frame(width: columns.source, alignment: .leading)
                        }
                    }
                    .frame(minHeight: SettingsLayout.rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("library-details-" + identity.suffix)
                .accessibilityLabel(Text(verbatim: identity.label)).accessibilityValue(status)
                .help("\(item.name) · \(item.originLabel) · \(status)")
                AstraIconButton("Manage \(identity.label)", icon: item.kind == "skill" ? "more-horizontal" : "chevron-right",
                                size: 13) { manage(item) }
                    .accessibilityIdentifier("library-manage-" + identity.suffix)
                    .frame(width: 26)
            }
            .padding(.horizontal, 12)
            .background(selected ? AstraStyle.selection : hovering ? AstraStyle.hover : Color.clear)
            .overlay(alignment: .bottom) { Divider() }
            .onHover { hovering = $0 }
            .disabled(model.busy)
        }
    }
}
