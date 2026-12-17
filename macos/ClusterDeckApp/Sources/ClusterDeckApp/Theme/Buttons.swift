import SwiftUI

/// Button styles equivalent to `.primary-button`, `.secondary-button`, `.danger-button` (+ `.compact-btn`).
enum CDButtonKind { case primary, secondary, danger }

struct CDButtonStyle: ButtonStyle {
    var kind: CDButtonKind = .secondary
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color = switch kind {
        case .primary: CD.accentContrast
        case .secondary: CD.textPrimary
        case .danger: CD.danger
        }
        let bg: Color = switch kind {
        case .primary: CD.accent
        case .secondary: CD.bgElevated
        case .danger: CD.dangerSoft
        }
        let stroke: Color = switch kind {
        case .primary: .clear
        case .secondary: CD.borderStrong
        case .danger: CD.dangerBorder
        }
        configuration.label
            .font(CD.Typo.ui(compact ? CD.Typo.sm : CD.Typo.md, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, compact ? CD.Space.s3 : CD.Space.s4)
            .frame(minHeight: compact ? 26 : CD.Size.rowHeight)
            .background(bg.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(stroke, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: CD.Radius.md))
    }
}

extension ButtonStyle where Self == CDButtonStyle {
    static var cdPrimary: CDButtonStyle { .init(kind: .primary) }
    static var cdSecondary: CDButtonStyle { .init(kind: .secondary) }
    static var cdDanger: CDButtonStyle { .init(kind: .danger) }
    static var cdPrimaryCompact: CDButtonStyle { .init(kind: .primary, compact: true) }
    static var cdSecondaryCompact: CDButtonStyle { .init(kind: .secondary, compact: true) }
    static var cdDangerCompact: CDButtonStyle { .init(kind: .danger, compact: true) }
}

/// Square icon-only button (`.icon-button` / `.danger-icon-button`).
struct CDIconButtonStyle: ButtonStyle {
    var danger = false
    var size: CGFloat = 28
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13))
            .foregroundStyle(danger ? CD.danger : CD.textSecondary)
            .frame(width: size, height: size)
            .background(configuration.isPressed ? CD.hoverRow : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(danger ? CD.dangerBorder : CD.border, lineWidth: 1))
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
    }
}

/// Icon button with a tooltip and accessibility label (port of ui/IconButton.tsx).
struct CDIconButton: View {
    var title: String
    var systemImage: String
    var danger = false
    var size: CGFloat = 28
    var action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: systemImage) }
            .buttonStyle(CDIconButtonStyle(danger: danger, size: size))
            .help(title)
            .accessibilityLabel(title)
    }
}

/// Port of ui/CopyButton.tsx: copies to the general pasteboard and flashes a check.
struct CDCopyButton: View {
    var text: String
    var title = "Copy to clipboard"
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .milliseconds(1500)); copied = false }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(copied ? CD.success : CD.textSecondary)
        }
        .buttonStyle(CDIconButtonStyle(size: 24))
        .help(copied ? "Copied!" : title)
        .accessibilityLabel(copied ? "Copied" : title)
    }
}

/// Port of the `.spin` refresh indicator.
struct CDSpinner: View {
    var size: CGFloat = 14
    var body: some View {
        ProgressView().controlSize(.small).scaleEffect(size / 16).frame(width: size, height: size)
    }
}

/// Label that swaps its icon for a spinner while busy.
struct CDBusyLabel: View {
    var title: String
    var systemImage: String?
    var busy: Bool
    var body: some View {
        HStack(spacing: CD.Space.s2 - 2) {
            if busy { CDSpinner(size: 12) } else if let systemImage { Image(systemName: systemImage) }
            Text(title)
        }
    }
}
