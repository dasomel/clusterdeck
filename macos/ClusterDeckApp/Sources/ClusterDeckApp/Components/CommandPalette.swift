import AppKit
import SwiftUI

/// ⌘K overlay of the main window: search field, fuzzy-ranked results, ↑ ↓ ↩ esc.
struct CommandPalette: View {
    @Environment(ProfilesStore.self) private var profiles
    @Environment(SectionStore.self) private var section
    @Environment(ClusterSessionsStore.self) private var sessions
    @Environment(StatusStore.self) private var status
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var query = ""
    @State private var selection = PaletteSelection()
    @State private var shown = false
    @State private var pointer = NSEvent.mouseLocation
    @FocusState private var focused: Bool

    private var results: [PaletteItem] {
        var facts: [String: PaletteClusterFacts] = [:]
        for p in profiles.profiles {
            let s = sessions.session(for: p)
            facts[p.id] = PaletteClusterFacts(busy: s.busy, connectLocked: sessions.connectingAll, health: sessions.health(p).label,
                                              endpointHosts: s.lastResult?.endpoints.map(\.host) ?? [])
        }
        return PaletteIndex.rank(query, PaletteIndex.build(profiles: profiles.profiles, facts: facts,
                                                           selectedId: profiles.selectedId))
    }

    var body: some View {
        let items = results
        let selected = selection.index(in: items) ?? 0
        ZStack(alignment: .top) {
            CD.scrim.contentShape(Rectangle()).onTapGesture { close() }.accessibilityHidden(true)
            panel(items, selected: selected)
                .padding(.top, 72)
                .scaleEffect(shown || reduceMotion ? 1 : 0.98, anchor: .top)
                .opacity(shown ? 1 : 0)
        }
        .onAppear {
            withAnimation(CD.motion(reduce: reduceMotion)) { shown = true }
            // Deferred: the field cannot take focus during its first update.
            Task { @MainActor in focused = true }
        }
        .accessibilityAddTraits(.isModal)
        // esc has to work wherever focus is, not only in the search field.
        .onExitCommand { close() }
        .background {
            Button("Close") { close() }
                .keyboardShortcut(.cancelAction)
                .opacity(0).accessibilityHidden(true).allowsHitTesting(false)
        }
        .onChange(of: items.map(\.id), initial: true) { selection.resolve(in: results) }
    }

    private func panel(_ items: [PaletteItem], selected: Int) -> some View {
        VStack(spacing: 0) {
            searchField
            Rectangle().fill(CD.border).frame(height: 1)
            if items.isEmpty {
                CDEmptyState(systemImage: "magnifyingglass", title: "No matches for “\(query)”",
                             description: "Try a cluster name, host or action.", compact: true) {
                    Button("Clear search") { query = "" }.buttonStyle(.cdSecondaryCompact)
                }
            } else {
                list(items, selected: selected)
            }
            Rectangle().fill(CD.border).frame(height: 1)
            HStack(spacing: CD.Space.s4) {
                Text("↑↓ select")
                Text("↩ run")
                Text("esc close")
                Spacer()
                Text(Format.count(items.count, "result"))
            }
            .font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
            .padding(.horizontal, CD.Space.s4).padding(.vertical, CD.Space.s2)
            .background(CD.bgSunken)
            .accessibilityHidden(true)
        }
        .frame(width: 580)
        .background(CD.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: CD.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.lg).stroke(CD.borderStrong, lineWidth: 1))
        .shadow(color: CD.shadow, radius: 24, y: 12)
    }

    private var searchField: some View {
        HStack(spacing: CD.Space.s3) {
            Image(systemName: "magnifyingglass").foregroundStyle(CD.textTertiary).accessibilityHidden(true)
            TextField("Search clusters and actions", text: $query)
                .textFieldStyle(.plain)
                .font(CD.Typo.ui(CD.Typo.lg))
                .foregroundStyle(CD.textPrimary)
                .autocorrectionDisabled()
                .focused($focused)
                .onChange(of: query) { selection.id = results.first?.id }
                // Key handlers re-read state: AppKit can hold on to a closure from an earlier render.
                .onSubmit { runSelected() }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.escape) { close(); return .handled }
                .onExitCommand { close() }
                .accessibilityLabel("Command palette search")
        }
        .padding(.horizontal, CD.Space.s4).frame(height: 48)
    }

    private func list(_ items: [PaletteItem], selected: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                        row(item, active: offset == selected)
                            .id(item.id)
                            .onContinuousHover { _ in
                                // Only a moving pointer selects; rows scrolling under a resting one must not.
                                let now = NSEvent.mouseLocation
                                guard now != pointer else { return }
                                pointer = now
                                selection.id = item.id
                            }
                    }
                }
                .padding(CD.Space.s2)
            }
            .frame(height: min(CGFloat(items.count) * 34 + CD.Space.s4, 356))
            .onChange(of: selected) { _, i in if items.indices.contains(i) { proxy.scrollTo(items[i].id) } }
            .onChange(of: query) { if let first = items.first { proxy.scrollTo(first.id, anchor: .top) } }
        }
    }

    private func row(_ item: PaletteItem, active: Bool) -> some View {
        Button { run(item) } label: {
            HStack(spacing: CD.Space.s3) {
                Image(systemName: item.systemImage).frame(width: 18)
                    .foregroundStyle(active ? CD.accent : CD.textSecondary)
                Text(item.title).font(CD.Typo.ui(CD.Typo.md, weight: active ? .semibold : .regular))
                    .foregroundStyle(CD.textPrimary).lineLimit(1).layoutPriority(1)
                if let subtitle = item.subtitle {
                    Text(subtitle).font(CD.Typo.caption).foregroundStyle(CD.textTertiary).lineLimit(1)
                }
                Spacer(minLength: CD.Space.s2)
                Text(active ? "↩" : item.category.rawValue)
                    .font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(active ? CD.accent : CD.textTertiary)
            }
            .padding(.horizontal, CD.Space.s3).frame(height: 32)
            .background(active ? CD.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel([item.title, item.subtitle].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func runSelected() {
        let items = results
        guard let index = selection.index(in: items) else { return }
        run(items[index])
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        let items = results
        selection.move(delta, in: items)
        guard let index = selection.index(in: items) else { return .handled }
        AccessibilityNotification.Announcement(items[index].title).post()
        return .handled
    }

    private func close() { section.paletteOpen = false }

    private func run(_ item: PaletteItem) {
        let commands = ClusterCommands(surface: .palette, profiles: profiles, sections: section, sessions: sessions, status: status)
        close()
        Task { await commands.perform(item.action) }
    }
}

/// The ⌘K menu item. A view so that it can reopen a closed main window.
struct PaletteCommandButton: View {
    var section: SectionStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Command Palette…") {
            // A sheet (editor, Doctor, confirmation) owns the window: the palette would open behind it.
            guard !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
            // A miniaturized window is not "visible": restore it rather than opening a second one.
            if let window = NSApp.windows.first(where: { $0.isMiniaturized && !($0 is NSPanel) }),
               !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                window.deminiaturize(nil)
                section.paletteOpen = true
            } else if !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                openWindow(id: "main")
                section.paletteOpen = true
            } else {
                section.paletteOpen.toggle()
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("k", modifiers: .command)
    }
}
