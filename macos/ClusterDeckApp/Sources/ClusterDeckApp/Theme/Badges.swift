import SwiftUI

/// Port of ui/Pill.tsx variants (`success/warning/danger` alias `ok/warn/fail`).
enum PillVariant: String, Sendable, Hashable {
    case ok, warn, fail, info, idle, skipped, success, warning, danger

    var normalized: PillVariant {
        switch self {
        case .success: .ok
        case .warning: .warn
        case .danger: .fail
        default: self
        }
    }

    var color: Color {
        switch normalized {
        case .ok: CD.success
        case .warn: CD.warning
        case .fail: CD.danger
        case .info: CD.info
        default: CD.textTertiary
        }
    }

    var softBackground: Color {
        switch normalized {
        case .ok: CD.successSoft
        case .warn: CD.warningSoft
        case .fail: CD.dangerSoft
        case .info: CD.infoSoft
        default: CD.bgSunken
        }
    }

    var borderColor: Color {
        switch normalized {
        case .ok: CD.successBorder
        case .warn: CD.warningBorder
        case .fail: CD.dangerBorder
        case .info: CD.infoBorder
        default: CD.border
        }
    }

    var systemImage: String {
        switch normalized {
        case .ok: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .fail: "xmark.circle.fill"
        case .info: "info.circle.fill"
        default: "circle"
        }
    }
}

struct CDPill: View {
    var variant: PillVariant = .idle
    var text: String
    var systemImage: String?
    var help: String?

    init(_ text: String, variant: PillVariant = .idle, systemImage: String? = nil, help: String? = nil) {
        self.text = text; self.variant = variant; self.systemImage = systemImage; self.help = help
    }

    init(_ config: StatusPillConfig) { self.init(config.label, variant: config.variant) }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage ?? variant.systemImage)
                .font(.system(size: variant.normalized == .idle || variant.normalized == .skipped ? 7 : 10, weight: .semibold))
                .accessibilityHidden(true)
            Text(text).font(CD.Typo.ui(CD.Typo.xs, weight: .medium))
        }
        .foregroundStyle(variant.color)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(variant.softBackground, in: Capsule())
        .overlay(Capsule().stroke(variant.borderColor, lineWidth: 1))
        .help(help ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// Port of ui/Tag.tsx: small neutral chip.
struct CDTag: View {
    var text: String
    var help: String?
    init(_ text: String, help: String? = nil) { self.text = text; self.help = help }
    var body: some View {
        Text(text)
            .font(CD.Typo.mono(CD.Typo.xs))
            .foregroundStyle(CD.textSecondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.sm))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.sm).stroke(CD.border, lineWidth: 1))
            .help(help ?? "")
    }
}

/// Numeric badge on a nav item.
struct CDCountBadge: View {
    var count: Int
    var body: some View {
        Text("\(count)")
            .font(CD.Typo.ui(CD.Typo.xs, weight: .semibold))
            .foregroundStyle(CD.accentContrast)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(CD.accent, in: Capsule())
            .accessibilityLabel(AccessibilityText.attentionCount(count))
    }
}
