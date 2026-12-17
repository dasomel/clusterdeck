import SwiftUI

/// Port of components/ConfirmModal.tsx. Present it as the content of `.sheet(...)`; Esc cancels (unless
/// busy). Danger confirmations never take Enter by default: Cancel is the default action.
struct ConfirmModal: View {
    var title: String
    var message: String
    var confirmLabel = "Delete"
    var cancelLabel = "Cancel"
    var isDanger = true
    var busy = false
    /// When set, the confirm button stays disabled until this exact text is typed.
    var confirmText: String?
    var confirmTextLabel: String?
    var onConfirm: () -> Void
    var onCancel: () -> Void

    @State private var typed = ""
    @FocusState private var inputFocused: Bool

    private var confirmBlocked: Bool { confirmText != nil && typed != confirmText }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            HStack(spacing: CD.Space.s2) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(isDanger ? CD.danger : CD.accent)
                Text(title).font(CD.Typo.title).foregroundStyle(CD.textPrimary).accessibilityAddTraits(.isHeader)
                Spacer()
                CDIconButton(title: "Cancel", systemImage: "xmark", size: 26) { if !busy { onCancel() } }
                    .disabled(busy)
            }
            Text(message)
                .font(CD.Typo.body).foregroundStyle(CD.textSecondary).lineSpacing(CD.Typo.lineSpacing)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .padding(.bottom, CD.Space.s2)

            if let confirmText {
                CDFormGroup(label: confirmTextLabel ?? "Type the name below to confirm") {
                    HStack(alignment: .top, spacing: CD.Space.s2) {
                        Text(confirmText).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                            .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
                            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
                        // Convenience only: the text is also selectable and the field is never paste-blocked.
                        CDCopyButton(text: confirmText, title: "Copy name")
                    }
                    TextField("", text: $typed)
                        .textFieldStyle(CDTextFieldStyle(mono: true))
                        .focused($inputFocused)
                        .disabled(busy)
                        .autocorrectionDisabled()
                        .onSubmit { if !confirmBlocked && !busy { onConfirm() } }
                        .accessibilityLabel(confirmTextLabel ?? "Type the name to confirm")
                }
            }

            HStack(spacing: CD.Space.s2) {
                Spacer()
                Button(cancelLabel, action: onCancel)
                    .buttonStyle(.cdSecondaryCompact)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button(action: onConfirm) { CDBusyLabel(title: confirmLabel, systemImage: nil, busy: busy) }
                    .buttonStyle(isDanger ? CDButtonStyle.cdDangerCompact : CDButtonStyle.cdPrimaryCompact)
                    .disabled(busy || confirmBlocked)
            }
        }
        .padding(CD.Space.s5)
        .frame(width: 440)
        .background(CD.bgElevated)
        .onAppear { if confirmText != nil { inputFocused = true } }
    }
}
