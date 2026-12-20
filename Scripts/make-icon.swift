// Draws the Cardamom app icon.
// usage: swift Scripts/make-icon.swift <out.png> [size] [variant]
//   variants: tile (default: card with spice label on pod green), tile-warm (card with pod on saffron)
import AppKit

let out = CommandLine.arguments[1]
let S = CommandLine.arguments.count > 2 ? CGFloat(Double(CommandLine.arguments[2])!) : 1024
let variant = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "tile"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
ctx.scaleBy(x: S / 1024, y: S / 1024)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a) }
func gradient(_ colors: [CGColor], _ locs: [CGFloat]? = nil) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locs)!
}
let both: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]

/// Fills `path` with a top-to-bottom gradient, with an optional drop shadow.
func fill(_ path: CGPath, _ colors: [CGColor], from: CGPoint, to: CGPoint, shadow: (CGFloat, CGFloat, CGColor)? = nil) {
    if let (dy, blur, color) = shadow {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -dy), blur: blur, color: color)
        ctx.addPath(path); ctx.setFillColor(colors[colors.count / 2]); ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    ctx.drawLinearGradient(gradient(colors), start: from, end: to, options: both)
    ctx.restoreGState()
}

/// Lens-shaped pod outline centred on the origin, lying along the x axis.
func podPath(halfLength L: CGFloat, halfThickness T: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: -L, y: 0))
    p.addCurve(to: CGPoint(x: L, y: 0), control1: CGPoint(x: -L * 0.5, y: T * 1.34), control2: CGPoint(x: L * 0.5, y: T * 1.34))
    p.addCurve(to: CGPoint(x: -L, y: 0), control1: CGPoint(x: L * 0.5, y: -T * 1.34), control2: CGPoint(x: -L * 0.5, y: -T * 1.34))
    p.closeSubpath()
    return p
}

// --- Background squircle (macOS icon grid: 824pt body inside 1024) ---
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let squircle = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
let top = CGPoint(x: 512, y: 924), bottom = CGPoint(x: 512, y: 100)
func background(_ colors: [CGColor]) {
    fill(squircle, colors, from: top, to: bottom, shadow: (12, 28, rgb(0, 0, 0, 0.30)))
    ctx.saveGState()
    ctx.addPath(squircle); ctx.clip()
    ctx.drawRadialGradient(gradient([rgb(255, 255, 255, 0.22), rgb(255, 255, 255, 0)]),
                           startCenter: CGPoint(x: 512, y: 980), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 980), endRadius: 620, options: [])
    ctx.restoreGState()
}

// MARK: - Building blocks: glossy, lit from above

func text(_ string: String, font: String, size: CGFloat, color: CGColor, centeredAt c: CGPoint, kern: CGFloat = 0) {
    let f = NSFont(name: font, size: size) ?? NSFont.systemFont(ofSize: size)
    let a = NSAttributedString(string: string, attributes: [.font: f, .foregroundColor: NSColor(cgColor: color)!, .kern: kern])
    let sz = a.size()
    a.draw(at: CGPoint(x: c.x - sz.width / 2, y: c.y - sz.height / 2))
}

func sdCardPath(_ w: CGFloat, _ h: CGFloat, r: CGFloat = 30, notch: CGFloat = 92) -> CGPath {
    let card = CGMutablePath()
    card.move(to: CGPoint(x: -w / 2 + r, y: -h / 2))
    card.addArc(tangent1End: CGPoint(x: w / 2, y: -h / 2), tangent2End: CGPoint(x: w / 2, y: h / 2), radius: r)
    card.addArc(tangent1End: CGPoint(x: w / 2, y: h / 2), tangent2End: CGPoint(x: -w / 2, y: h / 2), radius: r)
    card.addLine(to: CGPoint(x: -w / 2 + notch, y: h / 2))
    card.addLine(to: CGPoint(x: -w / 2, y: h / 2 - notch))
    card.addArc(tangent1End: CGPoint(x: -w / 2, y: -h / 2), tangent2End: CGPoint(x: w / 2, y: -h / 2), radius: r)
    card.closeSubpath()
    return card
}

/// A glossy plastic SD card centred on the origin. `label` draws inside the label rect.
func glossyCard(w: CGFloat, h: CGFloat, plastic: [CGColor], label: (CGRect) -> Void) {
    let card = sdCardPath(w, h)
    fill(card, plastic, from: CGPoint(x: 0, y: h / 2), to: CGPoint(x: 0, y: -h / 2), shadow: (22, 34, rgb(0, 0, 0, 0.50)))
    ctx.saveGState()
    ctx.addPath(card); ctx.clip()
    // bevel: light rim on top-left, dark rim at the bottom
    ctx.addPath(card); ctx.setStrokeColor(rgb(255, 255, 255, 0.35)); ctx.setLineWidth(10); ctx.strokePath()
    ctx.addPath(card.copy(using: [CGAffineTransform(translationX: 0, y: 5)])!)
    ctx.setStrokeColor(rgb(0, 0, 0, 0.35)); ctx.setLineWidth(8); ctx.strokePath()
    // Contacts as on the back of a real card: nine narrow gold pads running up to the
    // top edge, each in its own channel between plastic ribs. The pad in the cut corner
    // sits lower, following the chamfer.
    let n = 9, margin: CGFloat = 24, gap: CGFloat = 15
    let pw = (w - 2 * margin - gap * CGFloat(n - 1)) / CGFloat(n)
    let padBottom = h / 2 - 158
    for i in 0..<n {
        let x = -w / 2 + margin + CGFloat(i) * (pw + gap)
        let padTop = i == 0 ? h / 2 - 88 : h / 2 - 18
        let channel = CGRect(x: x - 4, y: padBottom - 5, width: pw + 8, height: (i == 0 ? padTop + 6 : h / 2 + 20) - (padBottom - 5))
        fill(CGPath(roundedRect: channel, cornerWidth: 5, cornerHeight: 5, transform: nil), [rgb(6, 8, 12), rgb(30, 33, 42)],
             from: CGPoint(x: 0, y: channel.maxY), to: CGPoint(x: 0, y: channel.minY))
        let pin = CGRect(x: x, y: padBottom, width: pw, height: padTop - padBottom)
        fill(CGPath(roundedRect: pin, cornerWidth: 3, cornerHeight: 3, transform: nil),
             [rgb(255, 238, 168), rgb(224, 176, 66), rgb(248, 212, 112)], from: CGPoint(x: pin.minX, y: 0), to: CGPoint(x: pin.maxX, y: 0))
    }
    // paper label
    let lr = CGRect(x: -w / 2 + 30, y: -h / 2 + 62, width: w - 60, height: h - 262)
    let lp = CGPath(roundedRect: lr, cornerWidth: 14, cornerHeight: 14, transform: nil)
    fill(lp, [rgb(255, 253, 244), rgb(240, 232, 208)], from: CGPoint(x: 0, y: lr.maxY), to: CGPoint(x: 0, y: lr.minY), shadow: (2, 5, rgb(0, 0, 0, 0.45)))
    ctx.saveGState(); ctx.addPath(lp); ctx.clip(); label(lr); ctx.restoreGState()
    // grip ridges under the label
    for i in 0..<3 {
        let y = -h / 2 + 22 + CGFloat(i) * 11
        ctx.move(to: CGPoint(x: -70, y: y)); ctx.addLine(to: CGPoint(x: 70, y: y))
        ctx.setStrokeColor(rgb(255, 255, 255, 0.16)); ctx.setLineWidth(4); ctx.setLineCap(.round); ctx.strokePath()
    }
    // gloss: the classic curved white sheen across the top half
    let gloss = CGMutablePath()
    gloss.move(to: CGPoint(x: -w, y: h))
    gloss.addLine(to: CGPoint(x: w, y: h))
    gloss.addLine(to: CGPoint(x: w, y: h * 0.16))
    gloss.addQuadCurve(to: CGPoint(x: -w, y: -h * 0.02), control: CGPoint(x: 0, y: h * 0.30))
    gloss.closeSubpath()
    ctx.addPath(gloss); ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(255, 255, 255, 0.34), rgb(255, 255, 255, 0.04)]),
                           start: CGPoint(x: 0, y: h / 2), end: CGPoint(x: 0, y: -h * 0.05), options: [])
    ctx.restoreGState()
    // write-protect switch
    // (on the right when the contacts face you)
    let sw = CGRect(x: w / 2 - 10, y: 30, width: 20, height: 64)
    fill(CGPath(roundedRect: sw, cornerWidth: 6, cornerHeight: 6, transform: nil), [rgb(250, 250, 252), rgb(170, 176, 188)],
         from: CGPoint(x: sw.minX, y: 0), to: CGPoint(x: sw.maxX, y: 0), shadow: (2, 4, rgb(0, 0, 0, 0.4)))
}

/// A plump, shiny green cardamom pod centred on the origin, lying along x.
func glossyPod(L: CGFloat, T: CGFloat) {
    let pod = podPath(halfLength: L, halfThickness: T)
    fill(pod, [rgb(214, 238, 140), rgb(128, 184, 76), rgb(58, 112, 44)], from: CGPoint(x: 0, y: T), to: CGPoint(x: 0, y: -T),
         shadow: (14, 22, rgb(0, 0, 0, 0.50)))
    ctx.saveGState()
    ctx.addPath(pod); ctx.clip()
    ctx.setLineCap(.round)
    for k in [0.6, 0.18, -0.26, -0.66] as [CGFloat] {
        let ridge = CGMutablePath()
        ridge.move(to: CGPoint(x: -L + 10, y: 0))
        ridge.addCurve(to: CGPoint(x: L - 10, y: 0), control1: CGPoint(x: -L * 0.5, y: T * 1.34 * k), control2: CGPoint(x: L * 0.5, y: T * 1.34 * k))
        ctx.addPath(ridge); ctx.setStrokeColor(rgb(36, 80, 30, 0.40)); ctx.setLineWidth(L / 40); ctx.strokePath()
    }
    let hi = CGMutablePath()
    hi.move(to: CGPoint(x: -L * 0.6, y: T * 0.5))
    hi.addCurve(to: CGPoint(x: L * 0.45, y: T * 0.58), control1: CGPoint(x: -L * 0.2, y: T * 0.98), control2: CGPoint(x: L * 0.15, y: T * 0.98))
    ctx.addPath(hi); ctx.setStrokeColor(rgb(255, 255, 255, 0.65)); ctx.setLineWidth(T * 0.2); ctx.strokePath()
    ctx.restoreGState()
    fill(CGPath(roundedRect: CGRect(x: L - 10, y: -T * 0.09, width: T * 0.4, height: T * 0.18), cornerWidth: T * 0.09, cornerHeight: T * 0.09, transform: nil),
         [rgb(176, 156, 92), rgb(112, 94, 50)], from: CGPoint(x: 0, y: T * 0.09), to: CGPoint(x: 0, y: -T * 0.09))
}

func spiceLabel(_ r: CGRect, big: Bool) {
    ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 14, dy: 14), cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.setStrokeColor(rgb(74, 124, 58)); ctx.setLineWidth(5); ctx.strokePath()
    ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 24, dy: 24), cornerWidth: 4, cornerHeight: 4, transform: nil))
    ctx.setStrokeColor(rgb(74, 124, 58, 0.6)); ctx.setLineWidth(2); ctx.strokePath()
    text("Cardamom", font: "Snell Roundhand Bold", size: big ? 84 : 66, color: rgb(46, 92, 44), centeredAt: CGPoint(x: r.midX, y: r.maxY - (big ? 92 : 78)))
    ctx.saveGState()
    ctx.translateBy(x: r.midX, y: r.midY - (big ? 20 : 14)); ctx.rotate(by: 18 * .pi / 180)
    glossyPod(L: big ? 118 : 92, T: big ? 58 : 46)
    ctx.restoreGState()
    text("PHOTO  IMPORT", font: "Copperplate", size: big ? 30 : 24, color: rgb(96, 82, 50), centeredAt: CGPoint(x: r.midX, y: r.minY + (big ? 64 : 54)), kern: 3)
}

let graphite = [rgb(92, 100, 118), rgb(40, 44, 56), rgb(20, 22, 30)]

switch variant {
case "tile-warm":
    // Same card on a warm saffron tile.
    background([rgb(255, 214, 120), rgb(236, 146, 56)])
    ctx.translateBy(x: 512, y: 506); ctx.rotate(by: -6 * .pi / 180)
    ctx.scaleBy(x: 0.74, y: 0.74)
    glossyCard(w: 600, h: 780, plastic: graphite) { r in
        ctx.saveGState()
        ctx.translateBy(x: r.midX, y: r.midY); ctx.rotate(by: 32 * .pi / 180)
        glossyPod(L: 205, T: 104)
        ctx.restoreGState()
    }

default:
    // Modern: full squircle in pod green, with the detailed card sitting on it.
    background([rgb(132, 186, 96), rgb(52, 110, 60)])
    ctx.translateBy(x: 512, y: 506); ctx.rotate(by: -6 * .pi / 180)
    ctx.scaleBy(x: 0.74, y: 0.74)
    glossyCard(w: 600, h: 780, plastic: graphite) { spiceLabel($0, big: true) }

}

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
