import SwiftUI

/// Port of screens/kubeconfig/BackupsTab.tsx.
struct BackupsTab: View {
    var backups: [KubeconfigBackupInfo]
    var busy: Bool
    var onReload: () async -> Void

    private enum Pending: Identifiable, Hashable {
        case move, restore(String), delete(String)
        var id: Self { self }
    }

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status
    @State private var pending: Pending?
    @State private var actionBusy = false

    private var disabled: Bool { busy || actionBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            HStack {
                Button { pending = .move } label: { Label("Move current config to ~/.kube/bak", systemImage: "archivebox") }
                    .buttonStyle(.cdSecondaryCompact).disabled(disabled)
                    .help("Move current active config to backup folder")
                Spacer()
                if let first = backups.first {
                    Button {
                        let dir = (first.path as NSString).deletingLastPathComponent
                        Task { await KubeconfigActions.openInFinder(dir, api: api, status: status) }
                    } label: { Label("Open in Finder", systemImage: "folder") }
                        .buttonStyle(.cdSecondaryCompact).help("Open backup folder in Finder")
                }
            }

            CDTableContainer {
                CDTableHeader {
                    HStack(spacing: CD.Space.s3) {
                        Text("Filename").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Modified").frame(width: 160, alignment: .leading)
                        Text("Size").frame(width: 70, alignment: .trailing)
                        Text("Actions").frame(width: 64, alignment: .trailing)
                    }
                }
                ForEach(backups) { b in
                    CDTableRow {
                        HStack(spacing: CD.Space.s3) {
                            Text(b.filename).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary)
                                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            Text(b.modifiedAt).font(CD.Typo.body).foregroundStyle(CD.textSecondary)
                                .lineLimit(1).frame(width: 160, alignment: .leading)
                            Text(Format.formatBytes(b.sizeBytes)).font(CD.Typo.body).foregroundStyle(CD.textSecondary)
                                .monospacedDigit().frame(width: 70, alignment: .trailing)
                            HStack(spacing: CD.Space.s1) {
                                CDIconButton(title: "Restore \(b.filename)", systemImage: "arrow.uturn.backward", size: 24) {
                                    pending = .restore(b.filename)
                                }.disabled(disabled)
                                CDIconButton(title: "Delete backup \(b.filename)", systemImage: "trash", danger: true, size: 24) {
                                    pending = .delete(b.filename)
                                }.disabled(disabled)
                            }
                            .frame(width: 64, alignment: .trailing)
                        }
                    }
                }
                if backups.isEmpty {
                    CDEmptyState(systemImage: "archivebox", title: "No backups in ~/.kube/bak",
                                 description: "Backups appear here when your kubeconfig is moved or merged.", compact: true)
                }
            }
            .accessibilityLabel("Kubeconfig Backups")
        }
        .sheet(item: $pending) { p in modal(for: p) }
    }

    @ViewBuilder
    private func modal(for p: Pending) -> some View {
        switch p {
        case .move:
            ConfirmModal(
                title: "Move current ~/.kube/config to backup?",
                message: "This moves your active ~/.kube/config to a timestamped file in ~/.kube/bak/. Your active config will be empty until a backup is restored or a cluster profile is merged.",
                confirmLabel: "Move to ~/.kube/bak", isDanger: false, busy: actionBusy,
                onConfirm: { run { await KubeconfigActions.moveCurrentConfig(api: api, status: status) } },
                onCancel: cancel)
        case .restore(let name):
            ConfirmModal(
                title: "Restore \"\(name)\"?",
                message: "This replaces ~/.kube/config with the contents of \"\(name)\". Any unsaved changes in your current config will be overwritten.",
                confirmLabel: "Restore backup", isDanger: false, busy: actionBusy,
                onConfirm: { run { await KubeconfigActions.restore(name, api: api, status: status) } },
                onCancel: cancel)
        case .delete(let name):
            ConfirmModal(
                title: "Delete backup \"\(name)\"?",
                message: "Are you sure you want to permanently delete backup \"\(name)\"? This cannot be undone.",
                confirmLabel: "Delete backup", isDanger: true, busy: actionBusy,
                onConfirm: { run { await KubeconfigActions.deleteBackup(name, api: api, status: status) } },
                onCancel: cancel)
        }
    }

    private func cancel() { if !actionBusy { pending = nil } }

    private func run(_ action: @escaping @MainActor () async -> Bool) {
        Task {
            actionBusy = true
            defer { actionBusy = false }
            if await action() {
                pending = nil
                await onReload()
            }
        }
    }
}
