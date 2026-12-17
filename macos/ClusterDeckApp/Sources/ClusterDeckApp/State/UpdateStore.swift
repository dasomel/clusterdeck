import AppKit
import Foundation
import Observation

/// ADR-0013 update check. Silent at launch; interactive (NSAlert) from the app menu.
@MainActor @Observable
final class UpdateStore {
    private(set) var available: (version: String, url: String)?
    private(set) var checking = false

    @ObservationIgnored private let api: ClusterDeckAPI

    init(api: ClusterDeckAPI = .live) { self.api = api }

    /// Menu title: "Check for Updates…" or "Update Available (vX)…".
    var menuTitle: String {
        if let available { return "Update Available (v\(available.version.trimmingPrefix("v")))…" }
        return "Check for Updates…"
    }

    /// Launch check: never shows UI, never throws.
    func checkSilently() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        if case .available(let v, let u)? = try? await api.checkForUpdate() { available = (v, u) }
    }

    /// Menu click: shows an alert for up-to-date/failed; opens the release page when available.
    func checkInteractively() async {
        if let available { await openRelease(available.url); return }
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            switch try await api.checkForUpdate() {
            case .available(let v, let u):
                available = (v, u)
                await openRelease(u)
            case .upToDate(let current):
                Self.alert(title: "ClusterDeck is up to date", message: "You are running the latest version (\(current)).")
            case .failed(let reason):
                Self.alert(title: "Could not check for updates", message: reason, style: .warning)
            }
        } catch {
            Self.alert(title: "Could not check for updates", message: (error as? APIError)?.message ?? error.localizedDescription, style: .warning)
        }
    }

    private func openRelease(_ url: String) async {
        do { try await api.openUpdateRelease(url: url) } catch {
            Self.alert(title: "Could not open the release page", message: (error as? APIError)?.message ?? error.localizedDescription, style: .warning)
        }
    }

    private static func alert(title: String, message: String, style: NSAlert.Style = .informational) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.alertStyle = style
        a.addButton(withTitle: "OK")
        a.runModal()
    }
}

private extension String {
    func trimmingPrefix(_ p: String) -> String { hasPrefix(p) ? String(dropFirst(p.count)) : self }
}
