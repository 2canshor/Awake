// Awake app icon generator (native AppKit vector render).
// Renders Apple's `cup.and.heat.waves.fill` SF Symbol in crisp white on a
// continuous-curvature macOS squircle in refined system blue -> indigo gradient.
import AppKit

let plateTop = NSColor(srgbRed: 64/255.0, green: 156/255.0, blue: 255/255.0, alpha: 1) // #409CFF system blue light
let plateMid = NSColor(srgbRed: 24/255.0, green: 112/255.0, blue: 242/255.0, alpha: 1) // #1870F2 Apple blue
let plateBot = NSColor(srgbRed: 72/255.0, green:  74/255.0, blue: 214/255.0, alpha: 1) // #484AD6 deep indigo

let outDir = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : FileManager.default.currentDirectoryPath
let iconset = "\(outDir)/Awake.iconset"

func squirclePath(rect: CGRect, n: CGFloat = 5.0) -> CGPath {
    let p = CGMutablePath()
    let cx = rect.midX, cy = rect.midY
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let ct = cos(t), st = sin(t)
        let x = cx + a * copysign(pow(abs(ct), 2.0 / n), ct)
        let y = cy + b * copysign(pow(abs(st), 2.0 / n), st)
        if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
    }
    p.closeSubpath()
    return p
}

func renderIcon(_ S: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let gutter = S * (100.0 / 1024.0)
    let plate = CGRect(x: gutter, y: gutter, width: S - 2 * gutter, height: S - 2 * gutter)
    let path = squirclePath(rect: plate)

    cg.saveGState()
    cg.addPath(path); cg.clip()
    let cs = CGColorSpaceCreateDeviceRGB()
    let grad = CGGradient(
        colorsSpace: cs,
        colors: [plateTop.cgColor, plateMid.cgColor, plateBot.cgColor] as CFArray,
        locations: [0, 0.52, 1]
    )!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: plate.minX, y: plate.maxY),
        end: CGPoint(x: plate.maxX, y: plate.minY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    let sheen = CGGradient(
        colorsSpace: cs,
        colors: [NSColor(white: 1, alpha: 0.28).cgColor, NSColor(white: 1, alpha: 0).cgColor] as CFArray,
        locations: [0, 1]
    )!
    let gc = CGPoint(x: plate.minX + plate.width * 0.30, y: plate.maxY - plate.height * 0.24)
    cg.drawRadialGradient(sheen, startCenter: gc, startRadius: 0, endCenter: gc, endRadius: plate.width * 0.68, options: [])
    cg.restoreGState()

    let small = S <= 64
    let symName = small ? "cup.and.saucer.fill" : "cup.and.heat.waves.fill"
    let cupFrac: CGFloat = small ? 0.64 : 0.60
    let cfg = NSImage.SymbolConfiguration(
        pointSize: plate.width * (small ? 0.70 : 0.62),
        weight: small ? .medium : .regular
    )
    if let sym = (NSImage(systemSymbolName: symName, accessibilityDescription: nil)
        ?? NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil))?
        .withSymbolConfiguration(cfg) {
        let sz = sym.size
        let scale = (plate.width * cupFrac) / max(sz.width, sz.height)
        let w = sz.width * scale, h = sz.height * scale
        let r = NSRect(x: plate.midX - w / 2, y: plate.midY - h / 2, width: w, height: h)
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -S * 0.006),
            blur: S * 0.016,
            color: NSColor(srgbRed: 0.06, green: 0.14, blue: 0.42, alpha: 0.45).cgColor
        )
        let tinted = NSImage(size: sz)
        tinted.lockFocus()
        NSColor.white.set()
        sym.draw(in: NSRect(origin: .zero, size: sz))
        NSRect(origin: .zero, size: sz).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.draw(in: r)
        cg.restoreGState()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let fm = FileManager.default
try? fm.removeItem(atPath: iconset)
try? fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

let specs: [(String, CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256),
    ("icon_256x256@2x", 512), ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs {
    try? renderIcon(px).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(iconset)/\(name).png"))
}
print("rendered Awake.iconset (\(specs.count) sizes)")
