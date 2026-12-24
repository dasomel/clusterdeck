import SwiftUI

/// Dismissible notice that Connect healed a recreated VM (ADR-0017). A dismissal is remembered per
/// profile and `detectedAt`, so a later recreation shows again.
struct RecreateNoticeBanner: View {
    var name: String
    var notice: RecreateNotice
    @AppStorage private var dismissedAt: String
    /// Mirrors the stored dismissal so the exit can animate (`AppStorage` writes drop the transaction).
    @State private var closed: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(profileId: String, name: String, notice: RecreateNotice, defaults: UserDefaults = .standard) {
        self.name = name
        self.notice = notice
        _dismissedAt = AppStorage(wrappedValue: "", "recreateNotice.dismissed.\(profileId)", store: defaults)
    }

    /// Names only what was actually healed (the core's message prefixes).
    static func summary(name: String, healed: [String]) -> String {
        let actions = [("SSH host key", "re-trusted the host key"), ("Endpoint", "updated endpoints"),
                       ("Kubeconfig", "refreshed kubeconfig")]
            .filter { prefix, _ in healed.contains { $0.hasPrefix(prefix) } }
            .map(\.1)
        let suffix = actions.isEmpty ? "." : " — ClusterDeck \(actions.joined(separator: ", "))."
        return "Looks like \(name) was recreated\(suffix)"
    }

    var body: some View {
        if dismissedAt != notice.detectedAt && closed != notice.detectedAt {
            VStack(alignment: .leading, spacing: CD.Space.s2) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "info.circle.fill").foregroundStyle(CD.info).accessibilityHidden(true)
                    Text(Self.summary(name: name, healed: notice.healed))
                        .font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                    Spacer()
                    Button {
                        withAnimation(CD.motion(reduce: reduceMotion)) { closed = notice.detectedAt }
                        dismissedAt = notice.detectedAt
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(CD.textSecondary).help("Dismiss").accessibilityLabel("Dismiss")
                }
                ForEach(Array(notice.healed.enumerated()), id: \.offset) { _, item in
                    Text(item).font(CD.Typo.monoBody).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                }
            }
            .padding(CD.Space.s3)
            .background(CD.infoSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.infoBorder, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .transition(.opacity)
        }
    }
}
