import SwiftUI

/// Column widths shared by the table header and rows.
enum InfraColumns {
    static let state: CGFloat = 112
    static let resources: CGFloat = 120
    static let disk: CGFloat = 110
    static let address: CGFloat = 140
    static let created: CGFloat = 84
    static let k8s: CGFloat = 96
}

struct InfrastructureTableHeader: View {
    var body: some View {
        CDTableHeader {
            HStack(spacing: CD.Space.s3) {
                Text("State").frame(width: InfraColumns.state, alignment: .leading)
                Text("Machine").frame(maxWidth: .infinity, alignment: .leading)
                Text("Resources").frame(width: InfraColumns.resources, alignment: .leading)
                Text("Disk").frame(width: InfraColumns.disk, alignment: .leading)
                Text("Address").frame(width: InfraColumns.address, alignment: .leading)
                Text("Created").frame(width: InfraColumns.created, alignment: .leading)
                Text("K8s").frame(width: InfraColumns.k8s, alignment: .leading)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Port of MachineRow.tsx.
struct MachineRow<NameCell: View>: View {
    var machine: Machine
    var createdAt: Int64?
    var nested = false
    /// Opens the delete confirmation; the button shows only when the backend allows deleting.
    var onDelete: ((Machine) -> Void)?
    var deleteBusy = false
    /// True for a collapsed identical-machine row: it stands for several machines, so no delete button.
    var isGroupRow = false
    @ViewBuilder var nameCell: () -> NameCell

    var body: some View {
        let state = StatusPills.machineState(machine.state)
        let k8s = StatusPills.k8s(machine.kubernetes)
        CDTableRow {
            HStack(spacing: CD.Space.s3) {
                HStack(spacing: CD.Space.s2) {
                    CDPill(state)
                    if let onDelete, !isGroupRow, let kind = machine.deleteKind {
                        Button { onDelete(machine) } label: { Image(systemName: "trash") }
                            .buttonStyle(CDIconButtonStyle(danger: true, size: 22))
                            .disabled(deleteBusy)
                            .help(kind == .prune ? "Remove stale entry" : "Delete machine")
                            .accessibilityLabel("Delete \(machine.name)")
                    }
                }
                .frame(width: InfraColumns.state, alignment: .leading)

                nameCell()
                    .padding(.leading, nested ? CD.Space.s6 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)

                resources.accessibilityLabel(AccessibilityText.field("CPU and memory", resourcesText))
                    .frame(width: InfraColumns.resources, alignment: .leading)
                Text(Format.formatDisk(machine.diskGib, machine.diskUsedGib))
                    .font(CD.Typo.ui(CD.Typo.xs)).monospacedDigit().foregroundStyle(CD.textPrimary)
                    .accessibilityLabel(AccessibilityText.field("Disk", Format.formatDisk(machine.diskGib, machine.diskUsedGib)))
                    .frame(width: InfraColumns.disk, alignment: .leading)
                address.accessibilityLabel(AccessibilityText.field("Address", machine.ips.isEmpty ? Format.dash : machine.ips.joined(separator: ", ")))
                    .frame(width: InfraColumns.address, alignment: .leading)
                Text(Format.formatDateMs(createdAt))
                    .font(CD.Typo.ui(CD.Typo.xs)).monospacedDigit().foregroundStyle(CD.textPrimary)
                    .help(Format.formatDateTimeTooltip(createdAt) ?? "")
                    .accessibilityLabel(AccessibilityText.field("Created", Format.formatDateMs(createdAt)))
                    .frame(width: InfraColumns.created, alignment: .leading)
                CDPill(k8s)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(AccessibilityText.field("Kubernetes", k8s.label))
                    .frame(width: InfraColumns.k8s, alignment: .leading)
            }
            .padding(.vertical, 4)
        }
        .accessibilityElement(children: .contain)
    }

    private var resourcesText: String {
        if machine.cpu == nil && machine.memoryGib == nil { return Format.dash }
        return "\(machine.cpu.map { Format.formatNum($0) + " CPU" } ?? Format.dash) · \(machine.memoryGib.map { Format.formatNum($0) + " GiB" } ?? Format.dash)"
    }

    @ViewBuilder private var resources: some View {
        if machine.cpu != nil || machine.memoryGib != nil {
            Text(resourcesText)
                .font(CD.Typo.ui(CD.Typo.xs)).monospacedDigit().foregroundStyle(CD.textPrimary)
        } else {
            Text(Format.dash).foregroundStyle(CD.textTertiary)
        }
    }

    @ViewBuilder private var address: some View {
        if machine.ips.isEmpty {
            Text("IP unknown").font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
        } else {
            Text(machine.ips.joined(separator: ", ")).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textPrimary)
                .textSelection(.enabled)
        }
    }
}

extension MachineRow where NameCell == MachineNameCell {
    init(machine: Machine, createdAt: Int64?, nested: Bool = false, onDelete: ((Machine) -> Void)? = nil, deleteBusy: Bool = false) {
        self.init(machine: machine, createdAt: createdAt, nested: nested, onDelete: onDelete, deleteBusy: deleteBusy,
                  isGroupRow: false) { MachineNameCell(machine: machine) }
    }
}

struct MachineNameCell: View {
    var machine: Machine
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(machine.name).font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textPrimary)
                .textSelection(.enabled)
            Text((machine.orchestrator.map { "\($0) → " } ?? "") + machine.runtime)
                .font(.system(size: 10)).foregroundStyle(CD.textTertiary)
        }
    }
}

/// Port of MachineGroupRows.tsx: one row per machine, or a collapsible row for identical machines.
struct MachineGroupRows: View {
    var group: MachineGroup
    var open: Bool
    var onToggle: () -> Void
    var onDeleteMachine: ((Machine) -> Void)?
    var busy: BusyTracker
    /// The whole environment is being deleted or set up.
    var groupBusy: Bool

    private func deleteBusy(_ m: Machine) -> Bool { groupBusy || busy.isBusy(m.id) }

    var body: some View {
        let machines = group.machines, rep = group.representative
        let stale = rep.state == "stale"
        if machines.count == 1 {
            MachineRow(machine: rep, createdAt: rep.createdAt, onDelete: onDeleteMachine, deleteBusy: deleteBusy(rep))
            if stale { StaleHint(machineName: rep.name) }
        } else {
            let names = machines.map(\.name)
            let full = names.joined(separator: ", ")
            MachineRow(machine: rep, createdAt: InfrastructureLogic.earliestCreated(machines), isGroupRow: true) {
                Button(action: onToggle) {
                    HStack(spacing: CD.Space.s2) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 11))
                        CDTag("×\(machines.count)")
                        Text(InfrastructureLogic.groupSummary(names)).font(CD.Typo.ui(CD.Typo.sm, weight: .semibold))
                    }
                    .foregroundStyle(CD.textPrimary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(full)
                .accessibilityLabel("\(machines.count) identical machines: \(full)")
                .accessibilityValue(open ? "expanded" : "collapsed")
            }
            if open {
                ForEach(machines) { m in
                    MachineRow(machine: m, createdAt: m.createdAt, nested: true, onDelete: onDeleteMachine, deleteBusy: deleteBusy(m))
                    if m.state == "stale" { StaleHint(machineName: m.name) }
                }
            } else if stale {
                StaleHint(machineName: "\(machines.count) machines")
            }
        }
    }
}

/// Port of EnvironmentGroup.tsx.
struct EnvironmentGroupView: View {
    var model: InfrastructureModel
    var environment: String
    var machines: [Machine]
    var mode: String
    var onSetUp: (String) -> Void
    var onDelete: (String) -> Void
    var onDeleteMachine: (Machine) -> Void

    var body: some View {
        let live = mode == "live"
        let groups = GroupMachines.groupIdentical(machines)
        let expanded = model.isExpanded(environment)
        let busy = model.busy.isBusy(environment)

        VStack(spacing: 0) {
            HStack(spacing: CD.Space.s2) {
                Button { model.toggleEnv(environment) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 12)).frame(width: 22, height: 22)
                }
                .buttonStyle(.plain).foregroundStyle(CD.textSecondary)
                .help(expanded ? "Collapse" : "Expand")
                .accessibilityLabel(expanded ? "Collapse \(environment)" : "Expand \(environment)")
                .accessibilityValue(expanded ? "expanded" : "collapsed")

                Text(environment).font(CD.Typo.mono(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                CDTag(InfrastructureLogic.machineCount(machines.count) + (groups.count < machines.count ? " (\(groups.count) distinct)" : ""))
                if InfrastructureLogic.k8sDetected(machines) {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles").font(.system(size: 10)).foregroundStyle(CD.accent)
                        Text("k8s detected")
                    }
                    .font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.sm))
                    .overlay(RoundedRectangle(cornerRadius: CD.Radius.sm).stroke(CD.border, lineWidth: 1))
                }
                Spacer(minLength: CD.Space.s2)
                if InfrastructureLogic.isEligible(machines, live: live) {
                    Button { onSetUp(environment) } label: { CDBusyLabel(title: "Set up cluster", systemImage: nil, busy: busy) }
                        .buttonStyle(.cdSecondaryCompact).disabled(busy)
                } else if !live {
                    Text("Demo data: nothing to connect").font(CD.Typo.ui(CD.Typo.xs)).italic().foregroundStyle(CD.textTertiary)
                }
                if InfrastructureLogic.isDeletable(machines, live: live) {
                    Button { onDelete(environment) } label: { CDBusyLabel(title: "Delete group", systemImage: "trash", busy: false) }
                        .buttonStyle(.cdDangerCompact).disabled(busy)
                }
            }
            .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CD.bgSunken)
            .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)

            if expanded {
                ForEach(groups) { g in
                    MachineGroupRows(group: g, open: model.isGroupOpen(environment: environment, group: g),
                                     onToggle: { model.toggleGroup(environment: environment, group: g) },
                                     onDeleteMachine: live ? onDeleteMachine : nil,
                                     busy: model.busy, groupBusy: busy)
                }
            }
        }
    }
}
