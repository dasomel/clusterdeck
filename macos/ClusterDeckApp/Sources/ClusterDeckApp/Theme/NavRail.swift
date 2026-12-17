import SwiftUI

/// Port of components/layout/NavRail.tsx.
struct NavRail: View {
    var section: AppSection
    var onSelect: (AppSection) -> Void
    var badges: [AppSection: Int] = [:]
    var effectiveScheme: ColorScheme
    var onToggleTheme: () -> Void
    var version: String

    private func item(_ s: AppSection) -> some View {
        let active = section == s
        return Button { onSelect(s) } label: {
            HStack(spacing: CD.Space.s2) {
                Image(systemName: s.systemImage).font(.system(size: 13, weight: active ? .semibold : .regular)).frame(width: 18)
                Text(s.label).font(CD.Typo.ui(CD.Typo.md, weight: active ? .semibold : .regular))
                Spacer(minLength: 0)
                if let n = badges[s], n > 0 { CDCountBadge(count: n) }
            }
            .foregroundStyle(active ? CD.accent : CD.textSecondary)
            .padding(.horizontal, CD.Space.s3).frame(height: 30)
            .background(active ? CD.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(s.label) (\(s.shortcutHint))")
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: CD.Space.s2) {
                Image(systemName: "shippingbox.fill").foregroundStyle(CD.accentContrast)
                    .frame(width: 30, height: 30).background(CD.accent, in: RoundedRectangle(cornerRadius: CD.Radius.md))
                VStack(alignment: .leading, spacing: 0) {
                    Text("ClusterDeck").font(CD.Typo.ui(14, weight: .semibold)).foregroundStyle(CD.textPrimary)
                    Text("cluster operator").font(CD.Typo.ui(10)).foregroundStyle(CD.textTertiary)
                }
            }
            .padding(CD.Space.s3)

            VStack(spacing: 2) {
                ForEach([AppSection.overview, .infrastructure, .clusters, .kubeconfig], id: \.self, content: item)
            }
            .padding(.horizontal, CD.Space.s2)

            Spacer(minLength: 0)
            item(.settings).padding(.horizontal, CD.Space.s2).padding(.bottom, CD.Space.s2)

            HStack {
                CDIconButton(title: effectiveScheme == .dark ? "Switch to light theme" : "Switch to dark theme",
                             systemImage: effectiveScheme == .dark ? "sun.max" : "moon", size: 28, action: onToggleTheme)
                Spacer()
                Text("v\(version)").font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
            }
            .padding(CD.Space.s3)
            .overlay(alignment: .top) { Rectangle().fill(CD.border).frame(height: 1) }
        }
        .frame(width: CD.Size.railWidth)
        .frame(maxHeight: .infinity)
        .background(CD.bgSunken)
        .overlay(alignment: .trailing) { Rectangle().fill(CD.border).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Primary")
    }
}
