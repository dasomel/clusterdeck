import SwiftUI

/// Port of src/screens/overview/InfraGlance.tsx.
struct InfraGlance: View {
    var inventory: Inventory?
    var loading: Bool
    var error: String?
    var onRetry: () -> Void
    var onOpen: () -> Void

    enum Phase: Equatable { case loading, failed(String), loaded, empty }

    /// Mirrors the React branch order: skeleton, then error, then data.
    static func phase(inventory: Inventory?, loading: Bool, error: String?) -> Phase {
        if inventory == nil && loading { return .loading }
        if inventory == nil, let error { return .failed(error) }
        return inventory != nil ? .loaded : .empty
    }

    static func headline(_ inv: Inventory) -> String { "\(inv.summary.running) running / \(inv.machines.count) VMs" }
    static func cpuText(_ inv: Inventory) -> String { "\(Format.formatNum(inv.summary.cpu)) / \(Format.formatNum(inv.host.cpu, suffix: " cores"))" }
    static func memText(_ inv: Inventory) -> String { "\(Format.formatNum(inv.summary.memoryGib)) / \(Format.formatNum(inv.host.memoryGib, suffix: " GiB"))" }

    var body: some View {
        CDCard {
            VStack(alignment: .leading, spacing: CD.Space.s3) {
                HStack {
                    Label { Text("Infrastructure").font(CD.Typo.title).foregroundStyle(CD.textPrimary) }
                        icon: { Image(systemName: "server.rack").foregroundStyle(CD.accent) }
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { onOpen() } label: {
                        HStack(spacing: 4) { Text("Open"); Image(systemName: "chevron.right").font(.system(size: 10)) }
                    }
                    .buttonStyle(.cdSecondaryCompact)
                    .accessibilityLabel("Open infrastructure")
                }
                switch Self.phase(inventory: inventory, loading: loading, error: error) {
                case .loading:
                    VStack(spacing: CD.Space.s2) { CDSkeleton(height: 20); CDSkeleton(height: 20); CDSkeleton(height: 20) }
                        .padding(.vertical, CD.Space.s2)
                        .accessibilityElement(children: .ignore).accessibilityLabel("Loading inventory")
                case .failed(let message):
                    VStack(alignment: .leading, spacing: CD.Space.s2) {
                        Text("Could not load inventory: \(message)").font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.danger)
                        Button("Retry") { onRetry() }.buttonStyle(.cdSecondaryCompact)
                    }
                    .padding(.vertical, CD.Space.s2)
                case .loaded:
                    if let inventory { loaded(inventory) }
                case .empty:
                    EmptyView()
                }
            }
        }
    }

    private func loaded(_ inv: Inventory) -> some View {
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            Text(Self.headline(inv)).font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textPrimary)
            VStack(spacing: CD.Space.s2) {
                resourceRow("CPU", Self.cpuText(inv), inv.summary.cpu, inv.host.cpu)
                resourceRow("Mem", Self.memText(inv), inv.summary.memoryGib, inv.host.memoryGib)
            }
            FlowLayoutPills(providers: inv.providers)
        }
    }

    private func resourceRow(_ label: String, _ text: String, _ value: Double, _ max: Double?) -> some View {
        HStack {
            Text(label).foregroundStyle(CD.textSecondary)
            Spacer()
            Text(text).monospacedDigit().foregroundStyle(CD.textPrimary)
            CDMeter(value: value, max: max, warning: max.map { value > $0 } ?? false, width: 80)
        }
        .font(CD.Typo.ui(CD.Typo.xs))
        .accessibilityElement(children: .combine)
    }
}

/// Provider status pills, wrapping onto multiple lines.
private struct FlowLayoutPills: View {
    var providers: [ProviderStatus]
    var body: some View {
        WrapLayout(spacing: CD.Space.s1) {
            ForEach(providers) { p in
                let pill = StatusPills.provider(p.status)
                CDPill("\(p.label) \(pill.label)", variant: pill.variant, help: p.message)
            }
        }
    }
}

/// Minimal wrapping horizontal layout.
private struct WrapLayout: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(subviews, width: proposal.width ?? .infinity).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = layout(subviews, width: bounds.width)
        for (i, p) in r.origins.enumerated() { subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified) }
    }
    private func layout(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, origins: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        var origins: [CGPoint] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxW = max(maxW, x - spacing)
        }
        return (CGSize(width: maxW, height: y + rowH), origins)
    }
}
