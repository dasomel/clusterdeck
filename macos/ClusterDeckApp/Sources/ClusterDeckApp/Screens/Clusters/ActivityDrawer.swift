import AppKit
import SwiftUI

/// Collapsible log of the current (or last) operation's progress events.
struct ActivityDrawer: View {
    var events: [ProgressEvent]
    var running: Bool
    @Binding var open: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: CD.Space.s2) {
                Button { open.toggle() } label: {
                    HStack(spacing: CD.Space.s2) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text("Activity").font(CD.Typo.ui(CD.Typo.sm, weight: .semibold))
                        if !open, let last = events.last {
                            Image(systemName: Self.glyph(last.state)).font(.system(size: 10))
                                .foregroundStyle(Self.color(last.state))
                                .accessibilityLabel(AccessibilityText.progressState(last.state))
                            Text(last.message).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(Self.color(last.state))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(CD.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "expanded" : "collapsed")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ProgressEvent.copyText(events), forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .milliseconds(1500)); copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy all", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.cdSecondaryCompact)
                .disabled(events.isEmpty)
            }
            .padding(.horizontal, CD.Space.s3).padding(.vertical, CD.Space.s1)

            if open {
                Rectangle().fill(CD.border).frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(events) { row($0).id($0.seq) }
                            if events.isEmpty {
                                Text(running ? "Waiting for the first event…" : "No activity")
                                    .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                            }
                        }
                        .padding(CD.Space.s2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 140)
                    .onChange(of: events.last?.seq, initial: true) { _, seq in
                        if let seq { proxy.scrollTo(seq, anchor: .bottom) }
                    }
                }
                .transition(.opacity)
            }
        }
        .cdMotion(open)
        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
    }

    static func color(_ state: ProgressState) -> Color {
        switch state {
        case .running: CD.accent
        case .ok: CD.success
        case .warn: CD.warning
        case .failed: CD.danger
        }
    }

    /// State is carried by shape as well as color.
    static func glyph(_ state: ProgressState) -> String {
        switch state {
        case .running: "arrow.triangle.2.circlepath"
        case .ok: "checkmark"
        case .warn: "exclamationmark.triangle"
        case .failed: "xmark"
        }
    }

    private func row(_ event: ProgressEvent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: CD.Space.s2) {
            Text(event.timeText).foregroundStyle(CD.textTertiary)
            Image(systemName: Self.glyph(event.state)).foregroundStyle(Self.color(event.state)).frame(width: 14)
                .accessibilityHidden(true)
            Image(systemName: event.step.systemImage).foregroundStyle(Self.color(event.state)).frame(width: 14)
            Text(event.message).foregroundStyle(event.state == .running ? CD.textSecondary : Self.color(event.state))
                .textSelection(.enabled)
        }
        .font(CD.Typo.mono(CD.Typo.xs))
        .accessibilityElement(children: .combine)
        .accessibilityValue(AccessibilityText.progressState(event.state))
    }
}
