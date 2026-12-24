import SwiftUI

/// Port of LocalRuntimePanel.tsx. Confirmation sheets are presented by the screen.
struct LocalRuntimePanel: View {
    var model: LocalRuntimeModel

    var body: some View {
        CDCollapsibleCard(id: "infrastructure.localRuntimes") {
            HStack(spacing: CD.Space.s2 - 2) {
                Image(systemName: "server.rack").font(.system(size: 12))
                Text("Local Runtimes (\(model.hosts.count))")
            }
        } actions: {
            Button { Task { await model.reload() } } label: {
                if model.loading { CDSpinner(size: 12) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(CDIconButtonStyle(size: 24)).disabled(model.loading)
            .help("Refresh local runtimes").accessibilityLabel("Refresh local runtimes")
        } content: {
            VStack(alignment: .leading, spacing: CD.Space.s2) {
                Text("Discovery for Colima, Lima, and Vagrant. Colima/Lima instances support Start/Stop/Restart, VM shell, and Docker/kube context access. Colima/Lima instances can be deleted here; Vagrant machines are deleted from the Infrastructure inventory.")
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                if model.hosts.isEmpty {
                    CDEmptyState(systemImage: "server.rack", title: "No local runtimes discovered",
                                 description: "Start a Colima, Lima or Vagrant machine on this Mac, then refresh.", compact: true) {
                        Button("Refresh") { Task { await model.reload() } }
                            .buttonStyle(.cdSecondaryCompact).disabled(model.loading)
                    }
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.hosts, id: \.self) { host in HostRow(model: model, host: host) }
                    }
                }
            }
        }
    }
}

private struct HostRow: View {
    var model: LocalRuntimeModel
    var host: DiscoveredLocalHost

    var body: some View {
        let isRunning = InfrastructureLogic.isRunning(host.status)
        let lifecycle = InfrastructureLogic.lifecycleProvider(host.provider) != nil
        let isBusy = model.busy.isBusy(LocalRuntimeModel.instanceKey(host))
        let hasContext = host.dockerContext != nil || host.kubeContext != nil
        let dash = Format.dash

        HStack(alignment: .top, spacing: CD.Space.s2) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: CD.Space.s2) {
                    Text(host.instanceName).font(CD.Typo.mono(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                        .textSelection(.enabled)
                    CDPill(host.status, variant: isRunning ? .success : .idle)
                    CDTag(host.provider)
                    if isBusy { CDSpinner(size: 12).accessibilityLabel("Working") }
                }
                Text("\(host.arch ?? "arch unknown") · \(host.cpus.map { "\($0) CPU" } ?? "CPU —") · \(Format.gib(host.memoryBytes.map(Double.init))) memory · \(Format.gib(host.diskBytes.map(Double.init))) disk")
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                Text("Runtime: \(host.runtime ?? dash) · Address: \(host.address.isEmpty ? dash : host.address + (host.port != 0 ? ":\(host.port)" : "")) · Docker: \(host.dockerContext ?? dash) · Kube: \(host.kubeContext ?? dash)")
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary).textSelection(.enabled)
            }
            Spacer(minLength: CD.Space.s2)
            HStack(spacing: 4) {
                if lifecycle && !isRunning {
                    icon("play.fill", "Start instance") { Task { await model.runLifecycle(host, .start) } }.disabled(isBusy)
                }
                if lifecycle && isRunning {
                    icon("stop.fill", "Stop instance", danger: true) { model.lifecycleConfirm = PendingLifecycle(action: .stop, host: host) }.disabled(isBusy)
                    icon("arrow.clockwise", "Restart instance") { model.lifecycleConfirm = PendingLifecycle(action: .restart, host: host) }.disabled(isBusy)
                    icon("terminal", "Open VM shell") { Task { await model.openShell(host) } }.disabled(isBusy)
                    if hasContext {
                        icon("link", "Open in runtime context") { Task { await model.openContext(host) } }.disabled(isBusy)
                    }
                }
                if lifecycle {
                    icon("trash", "Delete instance", danger: true) { Task { await model.planDelete(host) } }.disabled(isBusy)
                }
                icon("doc.on.doc", "Copy runtime info") { model.copyInfo(host) }
            }
        }
        .padding(.vertical, CD.Space.s2)
        .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private func icon(_ name: String, _ title: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 11)) }
            .buttonStyle(CDIconButtonStyle(danger: danger, size: 26))
            .help(title).accessibilityLabel("\(title) \(host.instanceName)")
    }
}
