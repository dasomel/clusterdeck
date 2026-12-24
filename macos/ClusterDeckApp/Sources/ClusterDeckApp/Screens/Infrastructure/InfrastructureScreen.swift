import SwiftUI

/// Infrastructure screen: provider strip, environment groups, local runtimes (port of
/// src/screens/infrastructure/InfrastructureScreen.tsx).
struct InfrastructureScreen: View {
    var isVisible: Bool
    var onClusterReady: (String) -> Void

    @Environment(\.api) private var api
    @Environment(InventoryStore.self) private var inventory
    @Environment(ProfilesStore.self) private var profiles
    @Environment(StatusStore.self) private var status

    var body: some View {
        InfrastructureContent(isVisible: isVisible, onClusterReady: onClusterReady,
                              inventory: inventory,
                              model: InfrastructureModel(api: api, inventory: inventory, profiles: profiles, status: status))
    }
}

private struct InfrastructureContent: View {
    var isVisible: Bool
    var onClusterReady: (String) -> Void
    var inventory: InventoryStore
    @Environment(SectionStore.self) private var section
    // `State(initialValue:)` keeps the first model; later inits (parent re-renders) are ignored.
    @State private var model: InfrastructureModel
    @FocusState private var filterFocused: Bool

    init(isVisible: Bool, onClusterReady: @escaping (String) -> Void, inventory: InventoryStore, model: InfrastructureModel) {
        self.isVisible = isVisible
        self.onClusterReady = onClusterReady
        self.inventory = inventory
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: CD.Space.s4) {
                    if inventory.demo { DemoBand { Task { await model.setDemo(false) } } }
                    if let error = inventory.error { errorBanner(error) }
                    content
                    LocalRuntimePanel(model: model.runtime).padding(.top, CD.Space.s2)
                }
                .padding(.horizontal, CD.Space.s6).padding(.vertical, CD.Space.s5)
            }
        }
        .background(CD.bg)
        .task(id: isVisible) { if isVisible { await model.didBecomeVisible() } }
        .onChange(of: section.refreshToken(for: .infrastructure)) { Task { await model.didBecomeVisible() } }
        .onKeyPress("/") {
            guard isVisible, !filterFocused else { return .ignored }
            filterFocused = true
            return .handled
        }
        .sheet(isPresented: Binding(get: { model.deleteEnv != nil }, set: { if !$0 { model.deleteEnv = nil } })) {
            if let pending = model.deleteEnv {
                TypedDeleteConfirm(
                    title: "Delete group \"\(pending.environment)\"?",
                    explain: "This permanently deletes \(InfrastructureLogic.machineCount(pending.plan.targets.count)) and every VM disk in this group. ClusterDeck profiles that reference them are not removed. If anything changes before you confirm, nothing is deleted.\n\n\(DeletePlanText.describe(pending.plan))",
                    confirmText: pending.environment, typeMessage: "Type the group name to confirm. This cannot be undone.",
                    confirmLabel: "Delete group", busy: model.busy.isBusy(pending.environment),
                    onConfirm: { Task { await model.runDeleteGroup(pending) } },
                    onCancel: { model.deleteEnv = nil })
            }
        }
        .sheet(isPresented: Binding(get: { model.deleteMachine != nil }, set: { if !$0 { model.deleteMachine = nil } })) {
            if let pending = model.deleteMachine {
                TypedDeleteConfirm(
                    title: "Delete \"\(pending.machine.name)\"?",
                    explain: "This permanently deletes the machine and its disk. It will be stopped first if it is running. ClusterDeck profiles that reference it are not removed. If anything changes before you confirm, nothing is deleted.\n\n\(DeletePlanText.describe(pending.plan))",
                    confirmText: pending.machine.name, typeMessage: "Type the machine name to confirm. This cannot be undone.",
                    confirmLabel: "Delete", busy: model.busy.isBusy(pending.machine.id),
                    onConfirm: { Task { await model.runDeleteMachine(pending) } },
                    onCancel: { model.deleteMachine = nil })
            }
        }
        .sheet(isPresented: Binding(get: { model.runtime.lifecycleConfirm != nil }, set: { if !$0 { model.runtime.lifecycleConfirm = nil } })) {
            if let pending = model.runtime.lifecycleConfirm {
                let stop = pending.action == .stop
                let name = pending.host.instanceName
                ConfirmModal(
                    title: "\(stop ? "Stop" : "Restart") \"\(name)\"?",
                    message: stop
                        ? "This stops the \(pending.host.provider) instance \"\(name)\". Containers and any workload running in it will be shut down."
                        : "This stops and restarts the \(pending.host.provider) instance \"\(name)\". Containers and any workload running in it will be interrupted.",
                    confirmLabel: stop ? "Stop" : "Restart", isDanger: stop,
                    busy: model.runtime.busy.isBusy(LocalRuntimeModel.instanceKey(pending.host)),
                    onConfirm: { Task { await model.runtime.confirmLifecycle() } },
                    onCancel: { model.runtime.lifecycleConfirm = nil })
            }
        }
        .sheet(isPresented: Binding(get: { model.runtime.deleteHost != nil }, set: { if !$0 { model.runtime.deleteHost = nil } })) {
            if let pending = model.runtime.deleteHost {
                TypedDeleteConfirm(
                    title: "Delete \"\(pending.host.instanceName)\"?",
                    explain: "This permanently deletes the \(pending.host.provider) VM and its disk. It will be stopped first if it is running. ClusterDeck profiles that reference it are not removed. If anything changes before you confirm, nothing is deleted.\n\n\(DeletePlanText.describe(pending.plan))",
                    confirmText: pending.host.instanceName, typeMessage: "Type the instance name to confirm. This cannot be undone.",
                    confirmLabel: "Delete", busy: model.runtime.busy.isBusy(LocalRuntimeModel.instanceKey(pending.host)),
                    onConfirm: { Task { await model.runtime.runDelete(pending) } },
                    onCancel: { model.runtime.deleteHost = nil })
            }
        }
    }

    // MARK: header

    private var header: some View {
        ScreenHeader("Infrastructure") {
            HStack(spacing: CD.Space.s2) {
                Text("VM inventory and local runtimes")
                if let ts = inventory.inventory?.timestamp, !ts.isEmpty {
                    Text("· updated \(Format.parseDate(ts).map(Format.formatTimeOnly) ?? ts)").font(CD.Typo.mono(CD.Typo.xs))
                }
            }
        } actions: {
            CDSegmented(options: [.init(value: false, label: "Live"), .init(value: true, label: "Demo")],
                        selection: Binding(get: { inventory.demo }, set: { v in Task { await model.setDemo(v) } }))
                .accessibilityLabel("Discovery mode")
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(CD.textTertiary)
                TextField("Filter machines (/)", text: $model.filter)
                    .textFieldStyle(.plain).font(CD.Typo.ui(CD.Typo.xs)).focused($filterFocused)
                    .accessibilityLabel("Filter machines by name, environment, or IP")
            }
            .padding(.horizontal, 8).frame(width: 190, height: 30)
            .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.borderStrong, lineWidth: 1))
            Button { Task { await inventory.refresh() } } label: {
                if inventory.loading { CDSpinner(size: 12) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(CDIconButtonStyle(size: 30)).disabled(inventory.loading)
            .help("Refresh inventory (⌘R)").accessibilityLabel("Refresh inventory")
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack {
            Text("Could not read inventory: \(error)").font(CD.Typo.caption).foregroundStyle(CD.danger).textSelection(.enabled)
            Spacer()
            Button("Retry") { Task { await inventory.refresh() } }.buttonStyle(.cdSecondaryCompact)
        }
        .padding(CD.Space.s3)
        .background(CD.dangerSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.dangerBorder, lineWidth: 1))
    }

    // MARK: body states

    @ViewBuilder private var content: some View {
        if let inv = inventory.inventory {
            let groups = InfrastructureLogic.filteredGroups(inv.machines, query: model.filter)
            VStack(alignment: .leading, spacing: CD.Space.s4) {
                ProviderStrip(providers: inv.providers)
                ResourceSummaryView(summary: inv.summary, host: inv.host)
                if inv.machines.isEmpty {
                    CDEmptyState(systemImage: "server.rack", title: "No virtual machines found",
                                 description: "ClusterDeck looks for Colima, VirtualBox, VMware Fusion, and Vagrant on this Mac.") {
                        Button("Try demo data") { Task { await model.setDemo(true) } }.buttonStyle(.cdSecondary)
                        Button("Refresh") { Task { await inventory.refresh() } }.buttonStyle(.cdPrimary)
                    }
                } else if groups.isEmpty {
                    CDEmptyState(systemImage: "magnifyingglass", title: "No matching machines", description: "No machines match \"\(model.filter)\".") {
                        Button("Clear filter") { model.filter = "" }.buttonStyle(.cdSecondary)
                    }
                } else {
                    CDTableContainer {
                        InfrastructureTableHeader()
                        ForEach(groups, id: \.environment) { g in
                            EnvironmentGroupView(
                                model: model, environment: g.environment, machines: g.machines, mode: inv.mode,
                                onSetUp: { env in Task { if let id = await model.setUpCluster(env) { onClusterReady(id) } } },
                                onDelete: { env in Task { await model.planDeleteGroup(env) } },
                                onDeleteMachine: { m in Task { await model.planDeleteMachine(m) } })
                        }
                    }
                    .accessibilityLabel("Virtual machine inventory by environment")
                    .accessibilityElement(children: .contain)
                }
            }
            .opacity(inventory.error != nil ? 0.6 : 1)
        } else if inventory.loading {
            VStack(spacing: CD.Space.s4) {
                CDSkeleton(height: 36); CDSkeleton(height: 80); CDSkeleton(height: 200)
            }
            .accessibilityElement(children: .ignore).accessibilityLabel("Loading inventory")
        } else if let error = inventory.error {
            CDEmptyState(systemImage: "exclamationmark.triangle", title: "Failed to load inventory", description: error) {
                Button("Retry") { Task { await inventory.refresh() } }.buttonStyle(.cdPrimary)
            }
        }
    }
}
