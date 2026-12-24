import SwiftUI

/// Port of PasswordPrompt.tsx. Values are bound to in-memory session state only; never persisted.
struct PasswordPrompt: View {
    var needsSsh: Bool
    var needsBootstrap: Bool
    @Binding var sshPassword: String
    @Binding var bootstrapPassword: String
    /// One-shot request to focus the first password field; reset once honored.
    @Binding var focus: Bool

    private enum Field: Hashable { case ssh, bootstrap }
    @FocusState private var focused: Field?

    var body: some View {
        if needsSsh || needsBootstrap {
            HStack(spacing: CD.Space.s4) {
                if needsSsh { field("SSH Password:", placeholder: "Enter SSH password", text: $sshPassword, id: .ssh) }
                if needsBootstrap { field("Bootstrap Password:", placeholder: "Enter bootstrap password", text: $bootstrapPassword, id: .bootstrap) }
                Text("Not saved. Cleared after each attempt.")
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)
            .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
            .onChange(of: focus, initial: true) { _, wanted in
                guard wanted else { return }
                focused = needsSsh ? .ssh : .bootstrap
                focus = false
            }
        }
    }

    private func field(_ label: String, placeholder: String, text: Binding<String>, id: Field) -> some View {
        HStack(spacing: CD.Space.s2) {
            Text(label).font(CD.Typo.ui(CD.Typo.xs, weight: .medium)).foregroundStyle(CD.textSecondary).fixedSize()
            SecureField(placeholder, text: text)
                .textFieldStyle(CDTextFieldStyle(mono: true))
                .frame(width: 170)
                .focused($focused, equals: id)
                .autocorrectionDisabled()
                .accessibilityLabel(label.replacingOccurrences(of: ":", with: ""))
        }
    }
}
