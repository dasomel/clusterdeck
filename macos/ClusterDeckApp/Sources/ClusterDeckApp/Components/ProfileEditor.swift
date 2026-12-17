import SwiftUI

/// Create/edit form for a profile (port of src/components/ProfileEditor.tsx). Presented as a sheet by the
/// Clusters screen. The Rust core validates and persists; this view only gives fast feedback and shows the
/// core's errors verbatim. No passwords are stored in profiles.
struct ProfileEditor: View {
    var initial: Profile?
    var onClose: () -> Void
    var onSaved: (Profile) -> Void
    var onDeleteRequest: (Profile) -> Void

    @Environment(\.api) private var api
    @Environment(StatusStore.self) private var status: StatusStore?
    @State private var model: ProfileEditorModel
    @State private var confirmDiscard = false

    init(initial: Profile?, onClose: @escaping () -> Void, onSaved: @escaping (Profile) -> Void,
         onDeleteRequest: @escaping (Profile) -> Void) {
        self.initial = initial
        self.onClose = onClose
        self.onSaved = onSaved
        self.onDeleteRequest = onDeleteRequest
        _model = State(initialValue: ProfileEditorModel(initial: initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form {
                identitySection
                ProfileEditorHostsSection(model: model)
                ProfileEditorBastionSection(model: model)
                ProfileEditorBootstrapSection(model: model)
                ProfileEditorKubeconfigSection(model: model)
                ProfileEditorNetworkSection(model: model, approvedZones: initial?.approvedDnsZones ?? [])
                ProfileEditorSsoSection(model: model)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(model.saving)
            Divider()
            footer
        }
        .frame(minWidth: 620, idealWidth: 680, minHeight: 560, idealHeight: 720)
        .background(CD.bg)
        .interactiveDismissDisabled(model.isDirty || model.saving)
        .task { await model.loadFingerprint(api: api) }
        .sheet(isPresented: $confirmDiscard) {
            ConfirmModal(title: "Discard changes?", message: "You have unsaved changes to this profile. Closing now will discard them.",
                         confirmLabel: "Discard changes", cancelLabel: "Keep editing",
                         onConfirm: { confirmDiscard = false; onClose() }, onCancel: { confirmDiscard = false })
        }
    }

    private func requestClose() {
        if model.isDirty { confirmDiscard = true } else { onClose() }
    }

    private func save() {
        Task {
            if let saved = await model.save(api: api, status: status) {
                onSaved(saved)
                onClose()
            }
        }
    }

    private var header: some View {
        HStack {
            Text(model.isEditing ? "Edit Profile" : "Create Profile")
                .font(CD.Typo.title).foregroundStyle(CD.textPrimary).accessibilityAddTraits(.isHeader)
            Spacer()
            CDIconButton(title: "Close", systemImage: "xmark", size: 26) { requestClose() }
                .disabled(model.saving)
        }
        .padding(.horizontal, CD.Space.s5).padding(.vertical, CD.Space.s3)
    }

    private var identitySection: some View {
        Section {
            TextField("Profile name *", text: $model.draft.name, prompt: Text("e.g. CKA Lab"))
            TextField("Profile ID *", text: $model.draft.id, prompt: Text("e.g. cka-lab"))
                .font(CD.Typo.monoBody).autocorrectionDisabled()
                .disabled(model.isEditing)
            if !model.isEditing {
                Text("lowercase letters, numbers, -, _ only").font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
            }
        } header: { Text("Profile Identity").accessibilityAddTraits(.isHeader) }
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: CD.Space.s3) {
            if model.isEditing, let initial {
                Button { onDeleteRequest(initial) } label: { Label("Delete profile", systemImage: "trash") }
                    .buttonStyle(.cdDangerCompact).disabled(model.saving)
            }
            if let e = model.saveError { ProfileEditorErrorText(text: e).frame(maxWidth: .infinity, alignment: .leading) }
            else { Spacer() }
            Button("Cancel") { requestClose() }
                .buttonStyle(.cdSecondary).keyboardShortcut(.cancelAction).disabled(model.saving)
            Button(action: save) { CDBusyLabel(title: model.saving ? "Saving…" : "Save", systemImage: nil, busy: model.saving) }
                .buttonStyle(.cdPrimary).keyboardShortcut(.defaultAction).disabled(model.saving)
        }
        .padding(.horizontal, CD.Space.s5).padding(.vertical, CD.Space.s3)
    }
}
