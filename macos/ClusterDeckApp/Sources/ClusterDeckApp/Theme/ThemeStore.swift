import Observation
import SwiftUI

/// Port of src/hooks/useTheme.ts: follows the system appearance unless the user picked one explicitly.
enum ThemeMode: String, Sendable, Hashable, CaseIterable {
    case system, light, dark
}

@MainActor @Observable
final class ThemeStore {
    static let storageKey = "clusterdeck-theme"

    private(set) var mode: ThemeMode
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = defaults.string(forKey: Self.storageKey).flatMap(ThemeMode.init(rawValue:)) ?? .system
    }

    var preferredColorScheme: ColorScheme? {
        switch mode {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    func setMode(_ m: ThemeMode) {
        mode = m
        if m == .system { defaults.removeObject(forKey: Self.storageKey) } else { defaults.set(m.rawValue, forKey: Self.storageKey) }
    }

    /// Resolved scheme given the system one (for the toggle icon).
    func effective(system: ColorScheme) -> ColorScheme { preferredColorScheme ?? system }

    /// Flip between light and dark relative to what is currently shown.
    func toggle(system: ColorScheme) { setMode(effective(system: system) == .dark ? .light : .dark) }
}
