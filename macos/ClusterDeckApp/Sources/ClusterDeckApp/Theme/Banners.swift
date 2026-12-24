import SwiftUI

/// Port of components/StatusBanner.tsx.
struct StatusBannerView: View {
    var message: StatusMessage
    var onDismiss: () -> Void
    var onAction: (NextAction) -> Void = { _ in }
    var isDisabled: (NextAction) -> Bool = { _ in false }

    private var color: Color {
        switch message.type { case .success: CD.success; case .warning: CD.warning; case .error: CD.danger }
    }
    private var soft: Color {
        switch message.type { case .success: CD.successSoft; case .warning: CD.warningSoft; case .error: CD.dangerSoft }
    }
    private var icon: String {
        message.type == .success ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack {
                Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
                Text(message.title).font(CD.Typo.ui(CD.Typo.md, weight: .semibold)).foregroundStyle(CD.textPrimary)
                    .accessibilityLabel(AccessibilityText.banner(message.type, message.title))
                Spacer()
                Text(message.time).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                Button(action: onDismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(CD.textSecondary).help("Dismiss").accessibilityLabel("Dismiss")
            }
            if let details = message.details, !details.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(details.enumerated()), id: \.offset) { _, d in
                        Text(d).font(CD.Typo.monoBody).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                    }
                }
            }
            if !message.nextActions.isEmpty {
                HStack(spacing: CD.Space.s2) {
                    ForEach(message.nextActions, id: \.self) { action in
                        Button(action.label) { onAction(action) }.buttonStyle(.cdSecondaryCompact)
                            .disabled(isDisabled(action))
                            .help(isDisabled(action) ? "Wait for the running operation to finish" : "")
                    }
                }
            }
        }
        .padding(CD.Space.s3)
        .background(soft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(color.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

/// Inline error/warning banner for a plain string (e.g. `.status-banner.error` inside a modal).
struct CDInlineBanner: View {
    var text: String
    var kind: StatusMessage.Kind = .error
    var body: some View {
        Text(text).font(CD.Typo.caption)
            .foregroundStyle(kind == .error ? CD.danger : CD.warning)
            .padding(CD.Space.s2)
            .accessibilityLabel(AccessibilityText.banner(kind, text))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(kind == .error ? CD.dangerSoft : CD.warningSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
    }
}

/// Port of layout/StatusDock.tsx: shows the shared banner from `StatusStore`.
struct StatusDock: View {
    @Environment(StatusStore.self) private var status
    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(ClusterSessionsStore.self) private var sessions

    var body: some View {
        // A stack that outlives the message, so the banner can animate out as well as in.
        VStack(spacing: 0) {
            if let message = status.statusMessage {
                StatusBannerView(message: message, onDismiss: { status.clearStatus() }, onAction: { action in
                    guard let id = message.profileId, let profile = profiles.profiles.first(where: { $0.id == id }) else { return }
                    profiles.select(id)
                    section.setSection(.clusters)
                    Task {
                        if await sessions.perform(action, on: profile) { section.focusConnectFor = id }
                    }
                }, isDisabled: { sessions.isBlocked($0, profileId: message.profileId) })
                .padding(.horizontal, CD.Space.s5).padding(.top, CD.Space.s2)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .cdMotion(status.statusMessage)
    }
}

/// Port of layout/ScreenHeader.tsx (title, optional meta + actions, then the status dock).
struct ScreenHeader<Meta: View, Actions: View>: View {
    var title: String
    @ViewBuilder var meta: () -> Meta
    @ViewBuilder var actions: () -> Actions

    init(_ title: String, @ViewBuilder meta: @escaping () -> Meta = { EmptyView() }, @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.title = title; self.meta = meta; self.actions = actions
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: CD.Space.s3) {
                Text(title).font(CD.Typo.screenTitle).foregroundStyle(CD.textPrimary).accessibilityAddTraits(.isHeader)
                meta().font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                Spacer()
                HStack(spacing: CD.Space.s2) { actions() }
            }
            .padding(.horizontal, CD.Space.s5).padding(.vertical, CD.Space.s3)
            .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
            StatusDock()
        }
    }
}
