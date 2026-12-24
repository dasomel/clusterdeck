import SwiftUI

/// Port of screens/kubeconfig/ContextsTab.tsx (plus the raw-view toggle backed by `include_raw`).
struct ContextsTab: View {
    var userConfig: UserKubeconfigDetails?
    var busy: Bool
    var onReload: () async -> Void

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status
    @Environment(SectionStore.self) private var section
    @State private var contextToDelete: String?
    @State private var actionBusy = false
    @State private var showRaw = false
    @State private var rawYaml: String?

    private var disabled: Bool { busy || actionBusy }

    var body: some View {
        if userConfig?.exists != true {
            Text("~/.kube/config does not exist. Use \"Merge to ~/.kube/config\" from a cluster to create it.")
                .font(CD.Typo.body).foregroundStyle(CD.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).padding(.vertical, CD.Space.s6)
        } else if let cfg = userConfig {
            content(cfg)
        }
    }

    @ViewBuilder
    private func content(_ cfg: UserKubeconfigDetails) -> some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack {
                Spacer()
                Toggle("Show raw kubeconfig", isOn: $showRaw)
                    .toggleStyle(.switch).controlSize(.small)
                    .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                    .accessibilityLabel("Show raw kubeconfig")
            }
            if showRaw {
                rawView
            } else {
                table(cfg)
            }
        }
        .onChange(of: showRaw) { _, on in
            if on { Task { rawYaml = await KubeconfigActions.loadRaw(api: api, status: status) } } else { rawYaml = nil }
        }
        .onChange(of: userConfig) { _, _ in
            if showRaw { Task { rawYaml = await KubeconfigActions.loadRaw(api: api, status: status) } }
        }
        .sheet(isPresented: Binding(get: { contextToDelete != nil }, set: { if !$0 { contextToDelete = nil } })) {
            if let name = contextToDelete {
                ConfirmModal(
                    title: "Delete context \"\(name)\"?",
                    message: "Are you sure you want to delete context \"\(name)\" from ~/.kube/config? This modifies your local kubeconfig file.",
                    confirmLabel: "Delete context", isDanger: true, busy: actionBusy,
                    onConfirm: { Task { await confirmDelete(name) } },
                    onCancel: { if !actionBusy { contextToDelete = nil } })
            }
        }
    }

    private var rawView: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(rawYaml ?? "Loading…")
                .font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary)
                .textSelection(.enabled)
                .padding(CD.Space.s3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 200, maxHeight: 480)
        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.lg).stroke(CD.border, lineWidth: 1))
        .accessibilityLabel("Raw kubeconfig")
    }

    private func table(_ cfg: UserKubeconfigDetails) -> some View {
        CDTableContainer {
            CDTableHeader {
                HStack(spacing: CD.Space.s3) {
                    Text("Context Name").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Cluster Server").frame(maxWidth: .infinity, alignment: .leading)
                    Text("User").frame(width: 120, alignment: .leading)
                    Text("Actions").frame(width: 64, alignment: .trailing)
                }
            }
            ForEach(cfg.contexts) { ctx in
                CDTableRow {
                    HStack(spacing: CD.Space.s3) {
                        HStack(spacing: CD.Space.s2) {
                            if ctx.isCurrent {
                                Image(systemName: "star.fill").font(.system(size: 12)).foregroundStyle(CD.accent)
                                    .help("Current active context").accessibilityLabel("Current active context")
                            }
                            Text(ctx.name).font(CD.Typo.mono(CD.Typo.sm, weight: ctx.isCurrent ? .semibold : .regular))
                                .foregroundStyle(CD.textPrimary).lineLimit(1).truncationMode(.middle)
                            if ctx.isCurrent { CDPill("current", variant: .info) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(ctx.server).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(ctx.user.isEmpty ? Format.dash : ctx.user).font(CD.Typo.body).foregroundStyle(CD.textSecondary)
                            .lineLimit(1).frame(width: 120, alignment: .leading)
                        HStack(spacing: CD.Space.s1) {
                            if !ctx.isCurrent {
                                CDIconButton(title: "Switch to context \(ctx.name)", systemImage: "checkmark.circle", size: 24) {
                                    Task { await switchTo(ctx.name) }
                                }.disabled(disabled)
                            }
                            CDIconButton(title: "Delete context \(ctx.name)", systemImage: "trash", danger: true, size: 24) {
                                contextToDelete = ctx.name
                            }.disabled(disabled)
                        }
                        .frame(width: 64, alignment: .trailing)
                    }
                }
            }
            if cfg.contexts.isEmpty {
                CDEmptyState(systemImage: "helm", title: "No contexts in ~/.kube/config",
                             description: "Merge a cluster’s kubeconfig from its Kubeconfig tab.", compact: true) {
                    Button("Go to Clusters") { section.setSection(.clusters) }.buttonStyle(.cdSecondaryCompact)
                }
            }
        }
        .accessibilityLabel("Kubernetes Contexts")
    }

    private func switchTo(_ name: String) async {
        actionBusy = true
        defer { actionBusy = false }
        if await KubeconfigActions.switchContext(name, api: api, status: status) { await onReload() }
    }

    private func confirmDelete(_ name: String) async {
        actionBusy = true
        defer { actionBusy = false }
        if await KubeconfigActions.deleteContext(name, api: api, status: status) {
            contextToDelete = nil
            await onReload()
        }
    }
}
