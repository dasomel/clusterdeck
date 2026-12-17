import SwiftUI

/// Port of components/TypedDeleteConfirm.tsx: irreversible deletes get two steps: explain first, then
/// type the name to confirm.
struct TypedDeleteConfirm: View {
    var title: String
    /// Step 1: what will be deleted.
    var explain: String
    /// Step 2: the exact text the user must type.
    var confirmText: String
    var typeMessage: String
    var confirmLabel: String
    var busy: Bool
    var onConfirm: () -> Void
    var onCancel: () -> Void

    @State private var step = 1

    var body: some View {
        if step == 1 {
            ConfirmModal(title: title, message: explain, confirmLabel: "Continue", onConfirm: { step = 2 }, onCancel: onCancel)
        } else {
            ConfirmModal(title: "Confirm permanent deletion", message: typeMessage, confirmLabel: confirmLabel, busy: busy,
                         confirmText: confirmText, onConfirm: onConfirm, onCancel: onCancel)
        }
    }
}
