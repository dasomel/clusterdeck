// Renders the ClusterDeck app icon (1024x1024 master PNG) with Core Graphics.
//   swift design/app-icon/render-icon.swift <out.png>
// Concept: a deck of glass cards (Profiles) with a cluster node graph on the front card, on a deep indigo
// squircle. Brand colours: sky blue #38BDF8, status green #4ADE80 (design/design-tokens.json).
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, a])!
}
guard let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("context") }
ctx.translateBy(x: 0, y: S); ctx.scaleBy(x: 1, y: -1) // top-left origin
ctx.setAllowsAntialiasing(true); ctx.interpolationQuality = .high

func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: stops.map { $0.0 } as CFArray, locations: stops.map { $0.1 })!
}
func squircle(_ r: CGRect, n: CGFloat = 5) -> CGPath {
    let p = CGMutablePath(); let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = r.midX + r.width / 2 * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = r.midY + r.height / 2 * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
    }
    p.closeSubpath(); return p
}
/// Strokes `path` with a vertical gradient (a "rim light"), clipped to the stroke itself.
func rim(_ path: CGPath, width: CGFloat, top: CGColor, bottom: CGColor, in rect: CGRect) {
    ctx.saveGState()
    ctx.addPath(path); ctx.setLineWidth(width); ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(gradient([(top, 0), (bottom, 1)]), start: CGPoint(x: 0, y: rect.minY), end: CGPoint(x: 0, y: rect.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

// MARK: plate (macOS icon grid: 824pt artwork centred in a 1024 canvas)
let plateRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let plate = squircle(plateRect)

// soft ground shadow
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 36, color: rgb(0x000000, 0.45))
ctx.addPath(plate); ctx.setFillColor(rgb(0x0B1030)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(plate); ctx.clip()
// base: indigo -> deep navy
ctx.drawLinearGradient(gradient([(rgb(0x2A3A9E), 0), (rgb(0x141C5C), 0.45), (rgb(0x070B24), 1)]),
                       start: CGPoint(x: 300, y: 100), end: CGPoint(x: 724, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// cyan glow rising from the bottom, violet bloom top-left
ctx.drawRadialGradient(gradient([(rgb(0x38BDF8, 0.55), 0), (rgb(0x38BDF8, 0), 1)]),
                       startCenter: CGPoint(x: 600, y: 930), startRadius: 0, endCenter: CGPoint(x: 600, y: 930), endRadius: 560, options: [])
ctx.drawRadialGradient(gradient([(rgb(0x8B7BFF, 0.40), 0), (rgb(0x8B7BFF, 0), 1)]),
                       startCenter: CGPoint(x: 250, y: 190), startRadius: 0, endCenter: CGPoint(x: 250, y: 190), endRadius: 420, options: [])
ctx.restoreGState()
rim(plate, width: 5, top: rgb(0xFFFFFF, 0.55), bottom: rgb(0xFFFFFF, 0.06), in: plateRect)

// MARK: deck of glass cards
struct Card { var w: CGFloat; var top: CGFloat; var fillA: CGFloat; var rimA: CGFloat }
let h: CGFloat = 330
let yShift: CGFloat = -14
let cards = [Card(w: 430, top: 318, fillA: 0.10, rimA: 0.30),
             Card(w: 484, top: 352, fillA: 0.16, rimA: 0.42),
             Card(w: 540, top: 388, fillA: 0.26, rimA: 0.65)]
var frontRect = CGRect.zero
for (i, c) in cards.enumerated() {
    let r = CGRect(x: 512 - c.w / 2, y: c.top + yShift, width: c.w, height: h)
    let path = CGPath(roundedRect: r, cornerWidth: 66, cornerHeight: 66, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 22), blur: 30, color: rgb(0x02061A, 0.45))
    ctx.addPath(path); ctx.setFillColor(rgb(0x1B2A7A, 0.35)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    ctx.drawLinearGradient(gradient([(rgb(0xFFFFFF, c.fillA + 0.10), 0), (rgb(0xB9D6FF, c.fillA * 0.45), 1)]),
                           start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
    rim(path, width: 3.5, top: rgb(0xFFFFFF, c.rimA), bottom: rgb(0xFFFFFF, c.rimA * 0.15), in: r)
    if i == cards.count - 1 {
        frontRect = r
        ctx.saveGState(); ctx.addPath(path); ctx.clip()
        ctx.drawRadialGradient(gradient([(rgb(0xFFFFFF, 0.30), 0), (rgb(0xFFFFFF, 0), 1)]),
                               startCenter: CGPoint(x: r.minX + 120, y: r.minY), startRadius: 0,
                               endCenter: CGPoint(x: r.minX + 120, y: r.minY), endRadius: 300, options: [])
        ctx.restoreGState()
    }
}

// MARK: cluster graph on the front card
let hub = CGPoint(x: frontRect.midX, y: frontRect.midY + 6)
let R: CGFloat = 124
let satSpecs: [(CGFloat, UInt32)] = [(-150, 0x38BDF8), (-30, 0x4ADE80), (90, 0xA5B4FC)]
var sats: [(CGPoint, UInt32)] = []
for spec in satSpecs {
    let a: CGFloat = spec.0 * CGFloat.pi / 180
    let px: CGFloat = hub.x + R * 1.25 * cos(a)
    let py: CGFloat = hub.y + R * sin(a)
    sats.append((CGPoint(x: px, y: py), spec.1))
}
func line(_ a: CGPoint, _ b: CGPoint, w: CGFloat, color: CGColor) {
    ctx.saveGState(); ctx.setLineCap(.round); ctx.setLineWidth(w); ctx.setStrokeColor(color)
    ctx.move(to: a); ctx.addLine(to: b); ctx.strokePath(); ctx.restoreGState()
}
// faint outer triangle (cluster mesh)
for i in 0..<3 { line(sats[i].0, sats[(i + 1) % 3].0, w: 5, color: rgb(0xFFFFFF, 0.22)) }
// spokes with glow
ctx.saveGState(); ctx.setShadow(offset: .zero, blur: 18, color: rgb(0x38BDF8, 0.9))
for s in sats { line(hub, s.0, w: 9, color: rgb(0x7DD3FC, 0.95)) }
ctx.restoreGState()
// satellites
for s in sats {
    ctx.saveGState(); ctx.setShadow(offset: .zero, blur: 26, color: rgb(s.1, 0.95))
    ctx.setFillColor(rgb(s.1)); ctx.fillEllipse(in: CGRect(x: s.0.x - 27, y: s.0.y - 27, width: 54, height: 54))
    ctx.restoreGState()
    ctx.setFillColor(rgb(0xFFFFFF, 0.9)); ctx.fillEllipse(in: CGRect(x: s.0.x - 10, y: s.0.y - 14, width: 16, height: 16))
}
// hub
ctx.saveGState(); ctx.setShadow(offset: .zero, blur: 40, color: rgb(0x38BDF8, 1))
let hubRect = CGRect(x: hub.x - 52, y: hub.y - 52, width: 104, height: 104)
ctx.addEllipse(in: hubRect); ctx.clip()
ctx.drawLinearGradient(gradient([(rgb(0xE0F2FE), 0), (rgb(0x38BDF8), 0.55), (rgb(0x4F46E5), 1)]),
                       start: CGPoint(x: hub.x - 34, y: hub.y - 52), end: CGPoint(x: hub.x + 34, y: hub.y + 52), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()
ctx.setFillColor(rgb(0xFFFFFF, 0.55)); ctx.fillEllipse(in: CGRect(x: hub.x - 26, y: hub.y - 38, width: 30, height: 20))

// MARK: write PNG
guard let img = ctx.makeImage() else { fatalError("image") }
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png")
guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil) else { fatalError("dest") }
CGImageDestinationAddImage(dest, img, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("write") }
print("wrote \(out.path)")
