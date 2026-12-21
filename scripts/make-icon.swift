// Draws the app icon: a mosaic of window tiles on a dark squircle.
// Usage: swift scripts/make-icon.swift Resources   (writes Resources/AppIcon.icns)
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources"
let size = 1024.0

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    let g = ctx.cgContext
    g.scaleBy(x: CGFloat(px) / size, y: CGFloat(px) / size)

    // macOS icon grid: an 824pt rounded square centred in 1024, with a soft shadow.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    g.saveGState()
    g.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.35))
    g.addPath(shape); g.setFillColor(rgb(0x1a1b26)); g.fillPath()
    g.restoreGState()
    g.saveGState()
    g.addPath(shape); g.clip()
    let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: [rgb(0x2a2f45), rgb(0x16161e)] as CFArray, locations: [0, 1])!
    g.drawLinearGradient(grad, start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])

    // The tiles: a main window and a stack, like the default layout.
    let inset = 64.0, gap = 30.0
    let area = body.insetBy(dx: inset + 18, dy: inset + 18)
    let mainW = (area.width - gap) * 0.56
    let right = area.width - gap - mainW
    let third = (area.height - 2 * gap) / 3
    let tiles: [(CGRect, UInt32)] = [
        (CGRect(x: area.minX, y: area.minY, width: mainW, height: area.height), 0x7aa2f7),
        (CGRect(x: area.minX + mainW + gap, y: area.maxY - third, width: right, height: third), 0xbb9af7),
        (CGRect(x: area.minX + mainW + gap, y: area.minY + third + gap, width: right, height: third), 0x7dcfff),
        (CGRect(x: area.minX + mainW + gap, y: area.minY, width: (right - gap) / 2, height: third), 0x9ece6a),
        (CGRect(x: area.minX + mainW + gap + (right + gap) / 2, y: area.minY, width: (right - gap) / 2, height: third), 0xe0af68),
    ]
    for (i, (r, c)) in tiles.enumerated() {
        let p = CGPath(roundedRect: r, cornerWidth: 34, cornerHeight: 34, transform: nil)
        g.addPath(p); g.setFillColor(rgb(c, i == 0 ? 1 : 0.92)); g.fillPath()
        // A light sheen on the top edge of each tile.
        g.saveGState(); g.addPath(p); g.clip()
        let sheen = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                               colors: [rgb(0xffffff, 0.28), rgb(0xffffff, 0)] as CFArray, locations: [0, 1])!
        g.drawLinearGradient(sheen, start: CGPoint(x: 0, y: r.maxY), end: CGPoint(x: 0, y: r.maxY - min(140, r.height * 0.5)), options: [])
        g.restoreGState()
    }
    // The focused (main) window gets a border, as Tessera draws one.
    let focus = CGPath(roundedRect: tiles[0].0.insetBy(dx: -11, dy: -11), cornerWidth: 44, cornerHeight: 44, transform: nil)
    g.addPath(focus); g.setStrokeColor(rgb(0xe1e3e4, 0.9)); g.setLineWidth(8); g.strokePath()
    g.restoreGState()

    // A hairline edge so the icon reads on light backgrounds too.
    g.addPath(shape); g.setStrokeColor(rgb(0xffffff, 0.08)); g.setLineWidth(2); g.strokePath()
    ctx.flushGraphics()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = NSTemporaryDirectory() + "AppIcon.iconset"
try? fm.removeItem(atPath: set)
try! fm.createDirectory(atPath: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try! render(s).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s).png"))
    try! render(s * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(s)x\(s)@2x.png"))
}
try! fm.createDirectory(atPath: out, withIntermediateDirectories: true)
try! render(1024).write(to: URL(fileURLWithPath: "\(out)/AppIcon.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", "\(out)/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote \(out)/AppIcon.icns" : "iconutil failed")
