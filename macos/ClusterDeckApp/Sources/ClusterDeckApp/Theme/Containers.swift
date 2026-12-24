import SwiftUI

/// `.panel-card`.
struct CDCard<Content: View>: View {
    var padding: CGFloat = CD.Space.s4
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.lg))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.lg).stroke(CD.border, lineWidth: 1))
            .shadow(color: CD.shadow, radius: 6, y: 1)
    }
}

/// Persisted open/closed state for collapsible cards, keyed by card id (UserDefaults, JSON map).
enum CollapsedCards {
    static let storageKey = "clusterdeck.collapsedCards"

    static func read(defaults: UserDefaults = .standard) -> [String: Bool] {
        guard let data = defaults.data(forKey: storageKey),
              let map = try? JSONDecoder().decode([String: Bool].self, from: data) else { return [:] }
        return map
    }

    static func write(_ id: String, open: Bool, defaults: UserDefaults = .standard) {
        var map = read(defaults: defaults)
        map[id] = open
        if let data = try? JSONEncoder().encode(map) { defaults.set(data, forKey: storageKey) }
    }
}

/// Port of ui/CollapsibleCard.tsx. `id` is stable per card type (not per profile).
struct CDCollapsibleCard<Title: View, Actions: View, Content: View>: View {
    var id: String
    var defaultOpen = true
    var onToggle: ((Bool) -> Void)?
    @ViewBuilder var title: () -> Title
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content
    @State private var open: Bool

    init(id: String, defaultOpen: Bool = true, onToggle: ((Bool) -> Void)? = nil,
         @ViewBuilder title: @escaping () -> Title,
         @ViewBuilder actions: @escaping () -> Actions = { EmptyView() },
         @ViewBuilder content: @escaping () -> Content) {
        self.id = id; self.defaultOpen = defaultOpen; self.onToggle = onToggle
        self.title = title; self.actions = actions; self.content = content
        _open = State(initialValue: CollapsedCards.read()[id] ?? defaultOpen)
    }

    var body: some View {
        CDCard {
            VStack(alignment: .leading, spacing: CD.Space.s3) {
                HStack {
                    Button {
                        open.toggle()
                        CollapsedCards.write(id, open: open)
                        onToggle?(open)
                    } label: {
                        HStack(spacing: CD.Space.s2 - 2) {
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                                .rotationEffect(.degrees(open ? 90 : 0))
                            title().font(CD.Typo.ui(CD.Typo.md, weight: .semibold))
                        }
                        .foregroundStyle(CD.textPrimary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityValue(open ? "expanded" : "collapsed")
                    Spacer()
                    actions()
                }
                if open { content().transition(.opacity) }
            }
        }
        .cdMotion(open)
    }
}

/// Port of ui/EmptyState.tsx.
struct CDEmptyState<Actions: View>: View {
    var systemImage: String?
    var title: String
    var description: String?
    /// Smaller form for empties inside a list, table, card or popover.
    var compact: Bool
    @ViewBuilder var actions: () -> Actions

    init(systemImage: String? = nil, title: String, description: String? = nil, compact: Bool = false,
         @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.systemImage = systemImage; self.title = title; self.description = description; self.compact = compact; self.actions = actions
    }

    var body: some View {
        VStack(spacing: CD.Space.s2) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: compact ? 20 : 28)).foregroundStyle(CD.textTertiary)
                    .accessibilityHidden(true)
            }
            Text(title).font(compact ? CD.Typo.ui(CD.Typo.md, weight: .semibold) : CD.Typo.title).foregroundStyle(CD.textPrimary)
                .multilineTextAlignment(.center)
            if let description {
                Text(description).font(compact ? CD.Typo.caption : CD.Typo.body).foregroundStyle(CD.textSecondary).multilineTextAlignment(.center)
            }
            HStack(spacing: CD.Space.s2) { actions() }
        }
        .frame(maxWidth: .infinity)
        .padding(compact ? CD.Space.s4 : CD.Space.s6)
    }
}

/// Port of ui/DefinitionList.tsx: two-column term/detail grid.
struct CDDefinitionList: View {
    struct Item: Identifiable {
        let id = UUID()
        var term: String
        var detail: AnyView
        init(_ term: String, @ViewBuilder detail: () -> some View) { self.term = term; self.detail = AnyView(detail()) }
        init(_ term: String, text: String, mono: Bool = false) {
            self.term = term
            self.detail = AnyView(Text(text).font(mono ? CD.Typo.monoBody : CD.Typo.body).foregroundStyle(CD.textPrimary).textSelection(.enabled))
        }
    }
    var items: [Item]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: CD.Space.s4, verticalSpacing: CD.Space.s2) {
            ForEach(items) { item in
                GridRow {
                    Text(item.term).font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                    item.detail.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Port of ui/Skeleton.tsx.
struct CDSkeleton: View {
    var width: CGFloat?
    var height: CGFloat = 16
    // Static on purpose: a repeatForever pulse forces a full SwiftUI display cycle every
    // frame for as long as a scan is slow to finish (measured ~18% of one core while idle).
    var body: some View {
        RoundedRectangle(cornerRadius: CD.Radius.sm)
            .fill(CD.border)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .opacity(0.6)
            .accessibilityHidden(true)
    }
}

/// Port of ui/Meter.tsx; renders nothing without a positive max.
struct CDMeter: View {
    var value: Double
    var max: Double?
    var warning = false
    var width: CGFloat = 100

    var body: some View {
        if let max, max > 0 {
            let fraction = Swift.min(1, Swift.max(0, value / max))
            let over = value > max || warning
            HStack(spacing: CD.Space.s1) {
                if over {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9)).foregroundStyle(CD.warning)
                }
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: CD.Radius.sm).fill(CD.border)
                    RoundedRectangle(cornerRadius: CD.Radius.sm)
                        .fill(over ? CD.warning : CD.accent)
                        .frame(width: width * fraction)
                }
                .frame(width: width, height: 6)
            }
            .accessibilityElement()
            .accessibilityValue(AccessibilityText.meter(value: value, max: max, over: over))
        }
    }
}

/// Port of ui/Segmented.tsx.
struct CDSegmented<Value: Hashable>: View {
    struct Option: Identifiable { var value: Value; var label: String; var id: Int { value.hashValue } }
    var options: [Option]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { opt in
                let selected = opt.value == selection
                Button { selection = opt.value } label: {
                    Text(opt.label).font(CD.Typo.ui(CD.Typo.sm, weight: .medium))
                        .foregroundStyle(selected ? CD.accentContrast : CD.textSecondary)
                        .padding(.horizontal, CD.Space.s3).padding(.vertical, 4)
                        .background(selected ? CD.accent : Color.clear, in: RoundedRectangle(cornerRadius: CD.Radius.sm))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
    }
}

/// Port of ui/Tabs.tsx: tab strip only; the caller switches content on `selection`.
struct CDTabBar: View {
    struct Tab: Identifiable, Hashable { var id: String; var label: String; var badge: Int? = nil }
    var tabs: [Tab]
    @Binding var selection: String

    var body: some View {
        HStack(spacing: CD.Space.s4) {
            ForEach(tabs) { tab in
                let selected = tab.id == selection
                Button { selection = tab.id } label: {
                    HStack(spacing: 6) {
                        Text(tab.label)
                        if let badge = tab.badge, badge > 0 { CDCountBadge(count: badge) }
                    }
                    .font(CD.Typo.ui(CD.Typo.md, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? CD.textPrimary : CD.textSecondary)
                    .padding(.vertical, CD.Space.s2)
                    .overlay(alignment: .bottom) { Rectangle().fill(selected ? CD.accent : .clear).frame(height: 2) }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
    }
}

/// Table-like row (`.data-table` tr): hover highlight and a bottom hairline.
struct CDTableRow<Content: View>: View {
    var selected = false
    @ViewBuilder var content: () -> Content
    @State private var hovering = false

    var body: some View {
        content()
            .padding(.horizontal, CD.Space.s3)
            .frame(minHeight: CD.Size.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? CD.accentSoft : (hovering ? CD.hoverRow : Color.clear))
            .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
            .onHover { hovering = $0 }
            .accessibilityElement(children: .contain)
    }
}

/// Table header row.
struct CDTableHeader<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .font(CD.Typo.ui(CD.Typo.xs, weight: .semibold))
            .foregroundStyle(CD.textTertiary)
            .textCase(.uppercase)
            .padding(.horizontal, CD.Space.s3)
            .frame(minHeight: 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CD.bgSunken)
            .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
    }
}

/// Bordered, rounded wrapper for table rows (`.data-table-container`).
struct CDTableContainer<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(spacing: 0) { content() }
            .background(CD.bgElevated)
            .clipShape(RoundedRectangle(cornerRadius: CD.Radius.lg))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.lg).stroke(CD.border, lineWidth: 1))
    }
}

/// Form field with label (`.form-group`).
struct CDFormGroup<Content: View>: View {
    var label: String
    var helper: String?
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: CD.Space.s1) {
            Text(label).font(CD.Typo.ui(CD.Typo.sm, weight: .medium)).foregroundStyle(CD.textSecondary)
            content()
            if let helper { Text(helper).font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary) }
        }
    }
}

/// Styled text input (`.form-input`).
struct CDTextFieldStyle: TextFieldStyle {
    var mono = false
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(mono ? CD.Typo.monoBody : CD.Typo.body)
            .padding(.horizontal, CD.Space.s2).frame(minHeight: 28)
            .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.borderStrong, lineWidth: 1))
    }
}
