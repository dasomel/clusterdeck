import SwiftUI

/// Port of DemoBand.tsx.
struct DemoBand: View {
    var onSwitchToLive: () -> Void

    var body: some View {
        HStack(spacing: CD.Space.s2) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(CD.warning)
            Text("DEMO MODE").font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textPrimary)
            Text("· Sample environments. No host commands are executed.")
                .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
            Spacer()
            Button("Switch to live", action: onSwitchToLive).buttonStyle(.cdSecondaryCompact)
        }
        .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s2)
        .background(CD.demoHatch, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.warningBorder, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Demo mode. Sample environments. No host commands are executed.")
    }
}

/// Port of StaleHint.tsx: cached Vagrant entry with no .vagrant data.
struct StaleHint: View {
    var machineName: String
    static let pruneCommand = "vagrant global-status --prune"

    var body: some View {
        HStack(spacing: CD.Space.s2) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(CD.warning)
            Text("\(Text(machineName).fontWeight(.semibold)): no .vagrant data found (cached entry). Clean up:")
            Text(Self.pruneCommand).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textPrimary)
                .textSelection(.enabled)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.sm))
                .overlay(RoundedRectangle(cornerRadius: CD.Radius.sm).stroke(CD.border, lineWidth: 1))
            CDCopyButton(text: Self.pruneCommand, title: "Copy cleanup command")
            Spacer(minLength: 0)
        }
        .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
        .padding(.leading, 36).padding(.trailing, CD.Space.s3).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CD.bgSunken)
        .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }
}

/// Port of ProviderStrip.tsx.
struct ProviderStrip: View {
    var providers: [ProviderStatus]

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack(alignment: .top, spacing: CD.Space.s2) {
                Text("PROVIDERS").font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textTertiary)
                    .tracking(0.6).padding(.top, 6)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: CD.Space.s2, alignment: .leading)],
                          alignment: .leading, spacing: CD.Space.s2) {
                    ForEach(providers) { p in
                        let pill = StatusPills.provider(p.status)
                        HStack(spacing: CD.Space.s2) {
                            Text(p.label).font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textPrimary)
                            CDPill(pill)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
                        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
                        .help(p.message.map { "\(p.label): \($0)" } ?? "\(p.label): \(p.status)")
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(p.label): \(pill.label)")
                    }
                }
            }
            ForEach(providers.filter { $0.status == "error" && !($0.message ?? "").isEmpty }) { p in
                (Text("\(p.label): ").fontWeight(.bold) + Text(p.message ?? ""))
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.danger)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(CD.dangerSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            }
        }
    }
}

/// Port of ResourceSummary.tsx.
struct ResourceSummaryView: View {
    var summary: InventorySummary
    var host: HostInfo

    private var cpuOver: Bool { host.cpu.map { summary.cpu > $0 } ?? false }
    private var memOver: Bool { host.memoryGib.map { summary.memoryGib > $0 } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s3) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: CD.Space.s3)], spacing: CD.Space.s3) {
                tile("Running machines", value: "\(summary.running)")
                tile("CPU allocated", value: Format.formatNum(summary.cpu), of: "/ \(Format.formatNum(host.cpu, suffix: " cores"))",
                     over: cpuOver, meter: (summary.cpu, host.cpu))
                tile("Memory allocated", value: Format.formatNum(summary.memoryGib), of: "/ \(Format.formatNum(host.memoryGib, suffix: " GiB"))",
                     over: memOver, meter: (summary.memoryGib, host.memoryGib))
                tile("Configured VM disks", value: Format.formatNum(summary.diskGib, suffix: " GiB"))
            }
            .accessibilityLabel("Resource allocation metrics")

            ForEach(Array(summary.warnings.enumerated()), id: \.offset) { _, w in warning(w) }
            if summary.unknownResources > 0 {
                warning("\(summary.unknownResources) running machine\(summary.unknownResources == 1 ? " has" : "s have") unknown resource allocations; totals are incomplete.")
            }

            HStack(spacing: CD.Space.s2) {
                Image(systemName: "info.circle").font(.system(size: 11))
                Text("Allocated resources are configuration values, not measured host usage. Unknown values are shown as —.")
            }
            .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(spacing: CD.Space.s2) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(CD.warning)
            Text(text).font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(CD.warningSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.warningBorder, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private func tile(_ label: String, value: String, of suffix: String? = nil, over: Bool = false,
                      meter: (Double, Double?)? = nil) -> some View {
        VStack(alignment: .leading, spacing: CD.Space.s1) {
            HStack {
                Text(label).font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(over ? CD.warning : CD.textTertiary)
                Spacer(minLength: 0)
                if let meter { CDMeter(value: meter.0, max: meter.1, warning: over, width: 80).accessibilityLabel("\(label) progress") }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(CD.Typo.ui(CD.Typo.xl, weight: .semibold)).monospacedDigit().foregroundStyle(CD.textPrimary)
                if let suffix { Text(suffix).font(CD.Typo.ui(CD.Typo.sm)).foregroundStyle(CD.textSecondary) }
            }
        }
        .padding(.horizontal, CD.Space.s4).padding(.vertical, CD.Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(over ? CD.warning : CD.border, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}
