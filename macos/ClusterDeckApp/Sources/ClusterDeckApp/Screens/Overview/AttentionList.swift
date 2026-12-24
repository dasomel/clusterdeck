import SwiftUI

/// Port of src/screens/overview/AttentionList.tsx.
struct AttentionList: View {
    var items: [AttentionItem]
    var lastCheckedTime: String
    var onOpenCluster: (String) -> Void
    var onOpenInfrastructure: () -> Void

    /// Button title and destination of an item (clusters with a profile id open the cluster).
    static func actionTitle(_ item: AttentionItem) -> String { item.target == .clusters ? "Open cluster" : "Open infrastructure" }

    var body: some View {
        CDCard {
            VStack(alignment: .leading, spacing: CD.Space.s3) {
                HStack {
                    Text("Needs attention").font(CD.Typo.title).foregroundStyle(CD.textPrimary).accessibilityAddTraits(.isHeader)
                    if !items.isEmpty { CDPill("\(items.count)", variant: .warning) }
                    Spacer()
                    Text("Checked \(lastCheckedTime)").font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                }
                if items.isEmpty {
                    Label {
                        Text("Nothing needs attention. All systems and clusters healthy.")
                            .font(CD.Typo.ui(CD.Typo.sm)).foregroundStyle(CD.textSecondary)
                    } icon: {
                        Image(systemName: "checkmark.circle").foregroundStyle(CD.success)
                    }
                    .padding(.vertical, CD.Space.s3)
                } else {
                    VStack(spacing: CD.Space.s2) {
                        ForEach(items) { item in row(item) }
                    }
                }
            }
        }
    }

    private func row(_ item: AttentionItem) -> some View {
        let isFail = item.severity == .fail
        return HStack(spacing: CD.Space.s3) {
            Image(systemName: isFail ? "xmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(isFail ? CD.danger : CD.warning)
                .accessibilityLabel(isFail ? "Failure" : "Warning")
            Text(item.message).font(CD.Typo.ui(CD.Typo.sm)).foregroundStyle(CD.textPrimary)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if item.target == .clusters, let id = item.profileId { onOpenCluster(id) } else { onOpenInfrastructure() }
            } label: {
                HStack(spacing: 4) { Text(Self.actionTitle(item)); Image(systemName: "chevron.right").font(.system(size: 10)) }
            }
            .buttonStyle(.cdSecondaryCompact)
            .accessibilityLabel("\(Self.actionTitle(item)): \(item.message)")
        }
        .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)
        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}
