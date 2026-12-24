import SwiftUI

/// Port of ClustersScreen.tsx: profile list + detail, editor and delete confirmation as sheets.
struct ClustersScreen: View {
    var isVisible: Bool
    var onNavigateToKubeconfig: () -> Void
    var focusConnectFor: String?

    @Environment(ProfilesStore.self) private var profiles
    @Environment(StatusStore.self) private var banner
    @Environment(SectionStore.self) private var section
    @Environment(ClusterSessionsStore.self) private var sessions
    @State private var editor: ClustersEditorState?
    @State private var profileToDelete: Profile?
    @State private var deleting = false

    var body: some View {
        HStack(spacing: 0) {
            ProfileList(
                profiles: profiles.profiles, selectedId: profiles.selectedId, stepsMap: stepsMap,
                onSelect: { profiles.select($0) },
                onAdd: { editor = ClustersEditorState(profile: nil) },
                onEdit: { editor = ClustersEditorState(profile: $0) },
                onDelete: { profileToDelete = $0 })

            VStack(spacing: 0) {
                StatusDock()
                if let selected = profiles.selected {
                    ClusterDetail(
                        profile: selected,
                        onEdit: { editor = ClustersEditorState(profile: selected) },
                        onDelete: { profileToDelete = selected },
                        onNavigateToKubeconfig: onNavigateToKubeconfig,
                        autoFocusConnect: focusConnectFor == selected.id,
                        isVisible: isVisible)
                        .id(selected.id)
                } else {
                    CDEmptyState(systemImage: "network", title: "No cluster selected",
                                 description: "Select a cluster from the list on the left or add a new cluster.") {
                        Button("Add cluster") { editor = ClustersEditorState(profile: nil) }.buttonStyle(.cdPrimary)
                    }
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(CD.bg)
        .onChange(of: section.refreshToken(for: .clusters)) { Task { await profiles.reload() } }
        .onChange(of: section.newClusterToken, initial: true) {
            // An open editor or delete confirmation wins over ⌘N.
            if section.takeNewClusterRequest() && editor == nil && profileToDelete == nil { editor = ClustersEditorState(profile: nil) }
        }
        .sheet(item: $editor) { state in
            ClustersEditorSheet(
                state: state, profileToDelete: $profileToDelete, deleting: deleting,
                onClose: { editor = nil },
                onSaved: { _ in Task { await profiles.reload() }; editor = nil },
                onConfirmDelete: { Task { await confirmDelete() } })
        }
        .sheet(item: Binding(get: { editor == nil ? profileToDelete : nil }, set: { if $0 == nil { profileToDelete = nil } })) { p in
            ClustersDeleteSheet(profile: p, busy: deleting,
                                onConfirm: { Task { await confirmDelete() } },
                                onCancel: { if !deleting { profileToDelete = nil } })
        }
    }

    private var stepsMap: [String: [RailStep]] {
        Dictionary(profiles.profiles.map { p in
            let s = sessions.session(for: p)
            return (p.id, Rail.derive(profile: p, lastResult: s.lastResult, status: s.status, activity: s.activity, progress: s.progress))
        }, uniquingKeysWith: { first, _ in first })
    }

    private func confirmDelete() async {
        guard let target = profileToDelete else { return }
        deleting = true
        defer { deleting = false }
        do {
            let view = try await profiles.remove(target)
            banner.pushStatus(ClustersDelete.success(view: view, profileName: target.name))
        } catch {
            banner.pushStatus(ClustersDelete.failure(message: ClusterSession.errorText(error)))
        }
        profileToDelete = nil
        if editor?.profile?.id == target.id { editor = nil }
    }
}

struct ClustersEditorState: Identifiable {
    let id = UUID()
    var profile: Profile?
}

/// The editor sheet. A delete request from inside the editor presents its confirmation as a nested sheet
/// so cancelling returns to the editor (React stacked a modal on the inline editor).
private struct ClustersEditorSheet: View {
    var state: ClustersEditorState
    @Binding var profileToDelete: Profile?
    var deleting: Bool
    var onClose: () -> Void
    var onSaved: (Profile) -> Void
    var onConfirmDelete: () -> Void

    var body: some View {
        ProfileEditor(initial: state.profile, onClose: onClose, onSaved: onSaved, onDeleteRequest: { profileToDelete = $0 })
            .frame(minWidth: 640, minHeight: 560)
            .background(CD.bg)
            .sheet(item: $profileToDelete) { p in
                ClustersDeleteSheet(profile: p, busy: deleting, onConfirm: onConfirmDelete,
                                    onCancel: { if !deleting { profileToDelete = nil } })
            }
    }
}

private struct ClustersDeleteSheet: View {
    var profile: Profile
    var busy: Bool
    var onConfirm: () -> Void
    var onCancel: () -> Void

    var body: some View {
        let copy = Messages.deleteProfileConfirm(profile)
        ConfirmModal(title: copy.title, message: copy.message, confirmLabel: copy.confirmLabel, busy: busy,
                     onConfirm: onConfirm, onCancel: onCancel)
    }
}
