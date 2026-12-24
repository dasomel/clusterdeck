import AppKit
import SwiftUI

/// Port of src/styles/tokens.css (OpenForge palette; light = warm paper/amber, dark = slate/sky).
/// This is the ONLY place raw colors may appear. Everything else uses `CD.*`.
enum CD {
    // MARK: adaptive colors

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static let bg = adaptive(light: rgb(0xF7F4EE), dark: rgb(0x0F141C))
    static let bgElevated = adaptive(light: rgb(0xFFFFFF), dark: rgb(0x161F2C))
    static let bgSunken = adaptive(light: rgb(0xECE7DD), dark: rgb(0x0B0F16))
    static let bgRaised = adaptive(light: rgb(0xFFFFFF), dark: rgb(0x1E2B3E))

    static let border = adaptive(light: rgb(0x141008, 0.12), dark: rgb(0x26354A))
    static let borderStrong = adaptive(light: rgb(0x141008, 0.47), dark: rgb(0x506B94))

    static let textPrimary = adaptive(light: rgb(0x1C1A16), dark: rgb(0xF1F5F9))
    static let textSecondary = adaptive(light: rgb(0x4A453B), dark: rgb(0xCBD5E1))
    static let textTertiary = adaptive(light: rgb(0x686258), dark: rgb(0x94A3B8))

    static let accent = adaptive(light: rgb(0x8B5312), dark: rgb(0x38BDF8))
    static let accentContrast = adaptive(light: rgb(0xFFF8EC), dark: rgb(0x031525))
    static let accentSoft = adaptive(light: rgb(0xC9781A, 0.12), dark: rgb(0x38BDF8, 0.15))

    static let success = adaptive(light: rgb(0x196E36), dark: rgb(0x4ADE80))
    static let successSoft = adaptive(light: rgb(0x1F8A44, 0.10), dark: rgb(0x4ADE80, 0.15))
    static let successBorder = adaptive(light: rgb(0x1F8A44, 0.25), dark: rgb(0x4ADE80, 0.30))
    static let warning = adaptive(light: rgb(0xB03000), dark: rgb(0xFBBF24))
    static let warningSoft = adaptive(light: rgb(0xD97706, 0.12), dark: rgb(0xFBBF24, 0.15))
    static let warningBorder = adaptive(light: rgb(0xD97706, 0.25), dark: rgb(0xFBBF24, 0.30))
    static let danger = adaptive(light: rgb(0xAB342C), dark: rgb(0xF87171))
    static let dangerSoft = adaptive(light: rgb(0xC23B32, 0.10), dark: rgb(0xF87171, 0.15))
    static let dangerBorder = adaptive(light: rgb(0xC23B32, 0.25), dark: rgb(0xF87171, 0.30))
    static let info = adaptive(light: rgb(0x026599), dark: rgb(0x38BDF8))
    static let infoSoft = adaptive(light: rgb(0x0284C7, 0.10), dark: rgb(0x38BDF8, 0.15))
    static let infoBorder = adaptive(light: rgb(0x0284C7, 0.25), dark: rgb(0x38BDF8, 0.30))

    static let hoverRow = adaptive(light: rgb(0x141008, 0.035), dark: rgb(0xFFFFFF, 0.04))
    static let pressRow = adaptive(light: rgb(0x141008, 0.07), dark: rgb(0xFFFFFF, 0.08))
    static let sidebarGrid = adaptive(light: rgb(0x141008, 0.05), dark: rgb(0xFFFFFF, 0.035))
    static let demoHatch = adaptive(light: rgb(0xD97706, 0.08), dark: rgb(0xFBBF24, 0.08))
    static let scrim = adaptive(light: rgb(0x141008, 0.45), dark: rgb(0x000000, 0.60))
    static let shadow = adaptive(light: rgb(0x141008, 0.08), dark: rgb(0x000000, 0.40))
    static var focusRing: Color { accent }

    // Text, status and control-outline pairs are held to WCAG AA by `ContrastTests`. The `*Soft` / `*Border`
    // tints keep the brighter brand hue on purpose; only the foreground colors are darkened in light mode.

    // MARK: motion

    /// The one transition curve. Reduce Motion gets `nil`: the change still happens, without movement.
    static func motion(reduce: Bool) -> Animation? { reduce ? nil : .easeOut(duration: 0.16) }

    // MARK: spacing / radius / sizes

    enum Space {
        static let s1: CGFloat = 4
        static let s2: CGFloat = 8
        static let s3: CGFloat = 12
        static let s4: CGFloat = 16
        static let s5: CGFloat = 20
        static let s6: CGFloat = 24
    }

    enum Radius {
        static let sm: CGFloat = 4
        static let md: CGFloat = 6
        static let lg: CGFloat = 10
    }

    enum Size {
        static let rowHeight: CGFloat = 32
        static let railWidth: CGFloat = 184
        static let listWidth: CGFloat = 232
    }

    // MARK: typography (11/12/13/15/20 px scale; mono = SF Mono)

    enum Typo {
        static let xs: CGFloat = 11
        static let sm: CGFloat = 12
        static let md: CGFloat = 13
        static let lg: CGFloat = 15
        static let xl: CGFloat = 20

        static func ui(_ size: CGFloat = md, weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
        static func mono(_ size: CGFloat = sm, weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }
        static let body = ui(md)
        static let caption = ui(sm)
        static let title = ui(lg, weight: .semibold)
        static let screenTitle = ui(xl, weight: .semibold)
        static let monoBody = mono(sm)
        static let lineSpacing: CGFloat = 3 // ~ line-height 1.45
    }
}

private struct CDMotionModifier<V: Equatable>: ViewModifier {
    var value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View { content.animation(CD.motion(reduce: reduceMotion), value: value) }
}

extension View {
    /// Animates changes driven by `value` with `CD.motion`, honoring Reduce Motion.
    func cdMotion<V: Equatable>(_ value: V) -> some View { modifier(CDMotionModifier(value: value)) }
}
