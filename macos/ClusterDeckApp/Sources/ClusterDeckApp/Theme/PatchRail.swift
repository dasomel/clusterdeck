import SwiftUI

/// Port of components/rail/PatchRail.tsx: the five-step Discover -> Verify workflow rail.
struct PatchRail: View {
    enum Variant { case full, mini }
    var steps: [RailStep]
    var variant: Variant = .full

    private static func icon(_ id: RailStepID) -> String {
        switch id {
        case .discover: "dot.radiowaves.left.and.right"
        case .bootstrap: "key"
        case .ssh: "terminal"
        case .kubeconfig: "arrow.down.doc"
        case .verify: "checkmark.shield"
        }
    }

    static func color(_ s: RailStepState) -> Color {
        switch s {
        case .ok: CD.success
        case .warn: CD.warning
        case .fail: CD.danger
        case .running: CD.accent
        case .idle, .skipped: CD.textTertiary
        }
    }

    /// Mini-rail marks differ by shape, not only color.
    private static func miniGlyph(_ s: RailStepState) -> String {
        switch s {
        case .ok: "checkmark.circle.fill"
        case .warn: "exclamationmark.triangle.fill"
        case .fail: "xmark.circle.fill"
        case .running: "arrow.triangle.2.circlepath"
        case .idle: "circle"
        case .skipped: "minus.circle"
        }
    }

    private func tooltip(_ s: RailStep) -> String { "\(s.label): \(s.state.rawValue)\(s.detail.map { " (\($0))" } ?? "")" }

    var body: some View {
        switch variant {
        case .mini:
            HStack(spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                    Image(systemName: Self.miniGlyph(step.state)).font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Self.color(step.state)).frame(width: 10, height: 10).help(tooltip(step))
                    if idx < steps.count - 1 { Rectangle().fill(CD.border).frame(width: 8, height: 1) }
                }
            }
            .accessibilityElement()
            .accessibilityLabel(AccessibilityText.rail(steps))
            .cdMotion(steps)
        case .full:
            HStack(alignment: .top, spacing: 0) {
                ForEach(steps) { step in
                    VStack(spacing: 4) {
                        ZStack {
                            Circle().fill(Self.color(step.state).opacity(0.15)).overlay(Circle().stroke(Self.color(step.state), lineWidth: 1.5))
                            switch step.state {
                            case .ok: Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                            case .warn: Image(systemName: "exclamationmark.triangle").font(.system(size: 10, weight: .bold))
                            case .fail: Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            case .running: CDSpinner(size: 12)
                            default: Image(systemName: Self.icon(step.id)).font(.system(size: 11))
                            }
                        }
                        .foregroundStyle(Self.color(step.state))
                        .frame(width: 28, height: 28)
                        Text(step.label).font(CD.Typo.ui(CD.Typo.sm, weight: .medium)).foregroundStyle(CD.textPrimary)
                        if let d = step.detail { Text(d).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary) }
                    }
                    .frame(maxWidth: .infinity)
                    .help(tooltip(step))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(AccessibilityText.railStep(step))
                }
            }
            .padding(.vertical, CD.Space.s2)
            .background(alignment: .top) { Rectangle().fill(CD.border).frame(height: 1).padding(.top, 22).padding(.horizontal, 40) }
            .cdMotion(steps)
        }
    }
}
