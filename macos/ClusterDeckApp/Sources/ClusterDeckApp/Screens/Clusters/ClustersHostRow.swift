import SwiftUI

/// Shared `.host-row` layout used by the Nodes and Trust tabs.
struct ClustersRow<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: CD.Space.s3) {
            VStack(alignment: .leading, spacing: 2) { leading() }
            Spacer(minLength: CD.Space.s2)
            HStack(spacing: CD.Space.s2 - 2) { trailing() }
        }
        .padding(.vertical, CD.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
    }
}

/// Small uppercase card title (`11px / 600 / tertiary`).
struct ClustersCardTitle: View {
    var text: String
    var body: some View {
        Text(text.uppercased()).font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textTertiary)
    }
}
