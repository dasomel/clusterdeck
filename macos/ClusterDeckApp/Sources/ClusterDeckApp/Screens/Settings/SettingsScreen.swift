import Observation
import SwiftUI

/// View state for Settings (port of the state block in src/screens/settings/SettingsScreen.tsx).
@MainActor @Observable
final class SettingsModel {
    private(set) var settings = AppSettings()
    private(set) var apps = InstalledApps(browsers: [], terminals: [])
    private(set) var loading = true

    @ObservationIgnored private let api: ClusterDeckAPI
    @ObservationIgnored private let status: StatusStore

    init(api: ClusterDeckAPI, status: StatusStore) { self.api = api; self.status = status }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            async let current = api.getAppSettings()
            async let installed = api.listInstalledApps()
            let (c, i) = try await (current, installed)
            settings = c
            apps = i
        } catch {
            status.pushStatus(.error, "Failed to load settings", [Self.describe(error)])
        }
    }

    func setBrowser(_ bundleId: String?) async { var n = settings; n.browser = bundleId; await save(n) }
    func setTerminal(_ bundleId: String?) async { var n = settings; n.terminal = bundleId; await save(n) }

    /// Optimistic update, rolled back when the core rejects it.
    private func save(_ next: AppSettings) async {
        let previous = settings
        settings = next
        do {
            try await api.setAppSettings(next)
            status.pushStatus(.success, "Settings saved")
        } catch {
            settings = previous
            status.pushStatus(.error, "Failed to save settings", [Self.describe(error)])
        }
    }

    /// A saved app that is no longer installed stays visible (and selected) rather than snapping to default.
    static func isMissing(_ value: String?, in choices: [AppChoice]) -> Bool {
        guard let value else { return false }
        return !choices.contains { $0.bundleId == value }
    }

    private static func describe(_ error: Error) -> String { (error as? APIError)?.message ?? String(describing: error) }
}

/// Port of src/screens/settings/SettingsScreen.tsx (ADR-0015 terminal/browser choices).
struct SettingsScreen: View {
    var isVisible: Bool

    @Environment(StatusStore.self) private var status
    @Environment(\.api) private var api
    @Environment(SectionStore.self) private var section
    @State private var model: SettingsModel?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader("Settings", actions: {
                CDIconButton(title: "Rescan installed applications", systemImage: "arrow.clockwise", size: 28) {
                    Task { await model?.load() }
                }
                .disabled(model?.loading ?? true)
            })
            ScrollView {
                VStack(alignment: .leading, spacing: CD.Space.s4) {
                    Text("Applications").font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textSecondary)
                        .textCase(.uppercase).accessibilityAddTraits(.isHeader)
                    if let model {
                        AppSelect(label: "Browser", defaultLabel: "System default", helper: "Used when ClusterDeck opens a URL.",
                                  choices: model.apps.browsers, value: model.settings.browser, disabled: model.loading) { v in
                            Task { await model.setBrowser(v) }
                        }
                        AppSelect(label: "Terminal for SSH", defaultLabel: "Terminal (default)", helper: "Used for SSH sessions and VM shells.",
                                  choices: model.apps.terminals, value: model.settings.terminal, disabled: model.loading) { v in
                            Task { await model.setTerminal(v) }
                        }
                    }
                }
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CD.Space.s6).padding(.vertical, CD.Space.s5)
            }
        }
        .task {
            if model == nil { model = SettingsModel(api: api, status: status) }
            if isVisible { await model?.load() }
        }
        // Kept mounted while hidden; rescan on show so newly installed apps appear.
        .onChange(of: isVisible) {
            if isVisible { Task { await model?.load() } }
        }
        .onChange(of: section.refreshToken(for: .settings)) { Task { await model?.load() } }
    }
}

private struct AppSelect: View {
    var label: String
    var defaultLabel: String
    var helper: String
    var choices: [AppChoice]
    var value: String?
    var disabled: Bool
    var onChange: (String?) -> Void

    private static let systemDefault = ""

    var body: some View {
        let missing = SettingsModel.isMissing(value, in: choices)
        CDFormGroup(label: label, helper: helper) {
            Picker(label, selection: Binding(
                get: { value ?? Self.systemDefault },
                set: { onChange($0 == Self.systemDefault ? nil : $0) }
            )) {
                Text(defaultLabel).tag(Self.systemDefault)
                ForEach(choices) { c in Text(c.name).tag(c.bundleId) }
                if missing, let value { Text("\(value) (not installed)").tag(value) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(disabled)
            .accessibilityLabel(label)
        }
    }
}
