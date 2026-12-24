import SwiftUI

/// Connection Doctor: one card per hop, with the fixes the core suggests.
struct DoctorSheet: View {
    var session: ClusterSession
    var profileName: String

    private static let hops: [(DoctorHopID, String)] = [
        (.vm, "Virtual machine"), (.ssh, "SSH"), (.kubeconfig, "Kubeconfig"), (.api, "Kubernetes API"), (.dns, "Host names"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: CD.Space.s2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connection Doctor").font(CD.Typo.title).foregroundStyle(CD.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    Text(profileName).font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                }
                Spacer()
                Button { Task { await session.openDoctor() } } label: {
                    CDBusyLabel(title: session.diagnosing ? "Checking…" : "Run again",
                                systemImage: "arrow.clockwise", busy: session.diagnosing)
                }
                .buttonStyle(.cdSecondaryCompact)
                .disabled(session.busy || session.diagnosing || session.fixing != nil)
                Button("Done") { session.closeDoctor() }
                    .buttonStyle(.cdPrimaryCompact)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(CD.Space.s4)
            Rectangle().fill(CD.border).frame(height: 1)

            ScrollView {
                VStack(spacing: CD.Space.s2) {
                    if let error = session.doctorError { CDInlineBanner(text: error) }
                    ForEach(Self.hops, id: \.0) { id, title in
                        DoctorHopCard(title: title, hop: session.doctorReport?.hops.first { $0.hop == id },
                                      diagnosing: session.diagnosing, fixing: session.fixing,
                                      disabled: session.busy || session.diagnosing || session.fixing != nil,
                                      connectLocked: session.connectLocked,
                                      onFix: { fix in Task { await session.requestFix(fix) } })
                    }
                }
                .padding(CD.Space.s4)
            }
        }
        .frame(width: 560, height: 600)
        .background(CD.bg)
        .sheet(item: Binding(get: { session.pendingFix }, set: { session.pendingFix = $0 })) { pending in
            ConfirmModal(title: pending.label, message: pending.message, confirmLabel: pending.label, isDanger: false,
                         onConfirm: { Task { await session.confirmPendingFix() } },
                         onCancel: { session.pendingFix = nil })
        }
    }
}

private struct DoctorHopCard: View {
    var title: String
    var hop: DoctorHop?
    var diagnosing: Bool
    var fixing: DoctorAction?
    var disabled: Bool
    var connectLocked: Bool
    var onFix: (DoctorFix) -> Void
    /// nil until toggled: failures start expanded.
    @State private var expanded: Bool?

    private var appearance: (symbol: String, color: Color, word: String) {
        switch hop?.status {
        case .ok: ("checkmark.circle.fill", CD.success, "OK")
        case .warn: ("exclamationmark.triangle.fill", CD.warning, "Warning")
        case .fail: ("xmark.circle.fill", CD.danger, "Failed")
        case .skipped: ("minus.circle", CD.textTertiary, "Skipped")
        case nil: ("circle.dashed", CD.textTertiary, "Not checked")
        }
    }

    var body: some View {
        let look = appearance
        let detail = hop?.detail.flatMap { $0.isEmpty ? nil : $0 }
        let showDetail = expanded ?? (hop?.status == .fail)
        CDCard(padding: CD.Space.s3) {
            VStack(alignment: .leading, spacing: CD.Space.s2) {
                HStack(alignment: .firstTextBaseline, spacing: CD.Space.s2) {
                    if diagnosing { CDSpinner(size: 14) } else {
                        Image(systemName: look.symbol).foregroundStyle(look.color).accessibilityHidden(true)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    Text(title).font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                        .accessibilityLabel("\(title): \(diagnosing ? "checking" : look.word)")
                    Spacer()
                    if detail != nil {
                        Button(showDetail ? "Hide details" : "Details") { expanded = !showDetail }
                            .buttonStyle(.plain).font(CD.Typo.caption).foregroundStyle(CD.accent)
                            .accessibilityLabel("\(title) details")
                    }
                }
                Text(hop?.summary ?? (diagnosing ? "Checking…" : "No result"))
                    .font(CD.Typo.caption).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if showDetail, let detail {
                    Text(detail).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                        .padding(CD.Space.s2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
                }
                let fixes = (hop?.fixes ?? []).filter { DoctorAction(rawValue: $0.action) != nil }
                if !fixes.isEmpty {
                    HStack(spacing: CD.Space.s2) {
                        ForEach(fixes, id: \.self) { fix in
                            Button { onFix(fix) } label: {
                                CDBusyLabel(title: fix.label, systemImage: nil, busy: fixing?.rawValue == fix.action)
                            }
                            .buttonStyle(.cdSecondaryCompact)
                            .disabled(disabled || (connectLocked && fix.action == DoctorAction.connect.rawValue))
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .cdMotion(hop)
        .cdMotion(diagnosing)
        .cdMotion(showDetail)
    }
}
