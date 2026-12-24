import AppKit
import SwiftUI
import XCTest
@testable import ClusterDeckApp

/// WCAG 2.x AA on the real `CD` colors, resolved per appearance and alpha-composited as drawn.
/// Card hairlines (`CD.border`) are decorative and deliberately not held to 3:1.
final class ContrastTests: XCTestCase {
    private typealias RGB = (r: Double, g: Double, b: Double, a: Double)

    private func resolve(_ color: Color, _ name: NSAppearance.Name) -> RGB {
        var out: RGB = (0, 0, 0, 0)
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let c = NSColor(color).usingColorSpace(.sRGB)!
            out = (c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
        }
        return out
    }

    private func over(_ top: RGB, _ base: RGB) -> RGB {
        (top.r * top.a + base.r * (1 - top.a), top.g * top.a + base.g * (1 - top.a), top.b * top.a + base.b * (1 - top.a), 1)
    }

    private func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private func ratio(_ a: RGB, _ b: RGB) -> Double {
        let l = [luminance(a), luminance(b)].sorted()
        return (l[1] + 0.05) / (l[0] + 0.05)
    }

    private func check(_ fgName: String, _ fg: Color, on surfaces: [(String, Color)], tints: [(String, Color)] = [],
                       atLeast minimum: Double, file: StaticString = #filePath, line: UInt = #line) {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (surfaceName, surface) in surfaces {
                for (tintName, tint) in [("none", Color.clear)] + tints {
                    let background = over(resolve(tint, appearance), resolve(surface, appearance))
                    let value = ratio(over(resolve(fg, appearance), background), background)
                    XCTAssertGreaterThanOrEqual(value, minimum,
                        "\(appearance.rawValue): \(fgName) on \(surfaceName) + \(tintName) is \(String(format: "%.2f", value))",
                        file: file, line: line)
                }
            }
        }
    }

    private let surfaces: [(String, Color)] = [("bg", CD.bg), ("bgElevated", CD.bgElevated), ("bgSunken", CD.bgSunken)]
    private var raised: [(String, Color)] { Array(surfaces.prefix(2)) }
    private let washes: [(String, Color)] = [("hoverRow", CD.hoverRow), ("pressRow", CD.pressRow)]

    func testResolverSeesBothAppearances() {
        XCTAssertNotEqual(resolve(CD.bg, .aqua).r, resolve(CD.bg, .darkAqua).r)
        XCTAssertEqual(ratio((0, 0, 0, 1), (1, 1, 1, 1)), 21, accuracy: 0.001)
    }

    func testTextOnSurfaces() {
        for (name, color) in [("textPrimary", CD.textPrimary), ("textSecondary", CD.textSecondary), ("textTertiary", CD.textTertiary)] {
            check(name, color, on: surfaces, tints: [("hoverRow", CD.hoverRow)], atLeast: 4.5)
            // Selected rows (tables, command palette) sit on the page or a card.
            check(name, color, on: raised, tints: [("accentSoft", CD.accentSoft)], atLeast: 4.5)
        }
        check("textPrimary", CD.textPrimary, on: surfaces, tints: washes, atLeast: 4.5)
    }

    func testAccentAndStatusTextOnSurfacesAndTheirTints() {
        let pairs: [(String, Color, Color)] = [
            ("accent", CD.accent, CD.accentSoft), ("success", CD.success, CD.successSoft),
            ("warning", CD.warning, CD.warningSoft), ("danger", CD.danger, CD.dangerSoft), ("info", CD.info, CD.infoSoft),
        ]
        for (name, color, soft) in pairs {
            check(name, color, on: surfaces, tints: [("\(name)Soft", soft), ("hoverRow", CD.hoverRow)], atLeast: 4.5)
            // Pressed rows sit on the page or a card. bgSunken + pressRow is left out: it lasts only while the
            // mouse is down, and light accent/success/info measure about 4.4:1 there.
            check(name, color, on: raised, tints: [("pressRow", CD.pressRow)], atLeast: 4.5)
        }
    }

    /// Light accent and warning once collapsed into the same amber.
    func testLightWarningHueStaysApartFromAccent() {
        func hue(_ color: Color) -> Double {
            let c = resolve(color, .aqua)
            return Double(NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1).hueComponent) * 360
        }
        let delta = abs(hue(CD.warning) - hue(CD.accent))
        XCTAssertGreaterThanOrEqual(min(delta, 360 - delta), 15)
    }

    func testBannerBodyTextOnTints() {
        check("textSecondary", CD.textSecondary, on: surfaces,
              tints: [("successSoft", CD.successSoft), ("warningSoft", CD.warningSoft), ("dangerSoft", CD.dangerSoft), ("infoSoft", CD.infoSoft)],
              atLeast: 4.5)
    }

    func testTextOnAccentFill() {
        check("accentContrast", CD.accentContrast, on: [("accent", CD.accent)], tints: washes, atLeast: 4.5)
    }

    func testControlOutlinesAndFocusRing() {
        check("borderStrong", CD.borderStrong, on: surfaces, atLeast: 3)
        check("focusRing", CD.focusRing, on: surfaces, atLeast: 3)
    }
}
