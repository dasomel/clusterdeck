import SwiftUI

/// Port of ProfileList.tsx as a native selection `List` (arrow keys / Home / End come from the list).
struct ProfileList: View {
    var profiles: [Profile]
    var selectedId: String?
    var stepsMap: [String: [RailStep]] = [:]
    var onSelect: (String) -> Void
    var onAdd: () -> Void
    var onEdit: (Profile) -> Void
    var onDelete: (Profile) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("CLUSTERS (\(profiles.count))")
                    .font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).tracking(0.6).foregroundStyle(CD.textTertiary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                CDIconButton(title: "Add cluster (⌘N)", systemImage: "plus", size: 24, action: onAdd)
                    .accessibilityLabel("Add cluster")
            }
            .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)

            if profiles.isEmpty {
                CDEmptyState(systemImage: "network", title: "No clusters yet",
                             description: "Add a cluster to connect to it.", compact: true) {
                    Button("Add cluster", action: onAdd).buttonStyle(.cdSecondaryCompact)
                }
                Spacer(minLength: 0)
            } else {
                List(selection: Binding(get: { selectedId }, set: { if let id = $0 { onSelect(id) } })) {
                    ForEach(profiles) { profile in
                        ClustersProfileRow(profile: profile, steps: stepsMap[profile.id], selected: profile.id == selectedId,
                                           onEdit: { onEdit(profile) }, onDelete: { onDelete(profile) })
                            .tag(profile.id)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .accessibilityLabel("Clusters")
            }
        }
        .frame(width: CD.Size.listWidth)
        .background(CD.bgSunken)
        .overlay(alignment: .trailing) { Rectangle().fill(CD.border).frame(width: 1) }
    }
}

private struct ClustersProfileRow: View {
    var profile: Profile
    var steps: [RailStep]?
    var selected: Bool
    var onEdit: () -> Void
    var onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: CD.Space.s1) {
                Text(profile.name).font(CD.Typo.ui(CD.Typo.md, weight: .medium)).foregroundStyle(CD.textPrimary)
                    .lineLimit(1).truncationMode(.tail).help(profile.name)
                Spacer(minLength: 0)
                if hovering || selected {
                    CDIconButton(title: "Edit \(profile.name)", systemImage: "pencil", size: 20, action: onEdit)
                    CDIconButton(title: "Delete \(profile.name)", systemImage: "trash", danger: true, size: 20, action: onDelete)
                }
            }
            HStack(spacing: CD.Space.s2) {
                Text("\(profile.hosts.count) \(profile.hosts.count == 1 ? "host" : "hosts") · \(profile.bastion != nil ? "Bastion" : "Direct")")
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                if let steps { PatchRail(steps: steps, variant: .mini) }
            }
        }
        .padding(.vertical, 2).padding(.horizontal, CD.Space.s1)
        // Selected rows keep the native sidebar highlight.
        .background(hovering && !selected ? CD.hoverRow : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .contentShape(Rectangle())
        .cdMotion(hovering)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Edit") { onEdit() }
            Button("Delete…", role: .destructive) { onDelete() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Edit \(profile.name)", onEdit)
        .accessibilityAction(named: "Delete \(profile.name)", onDelete)
    }
}
