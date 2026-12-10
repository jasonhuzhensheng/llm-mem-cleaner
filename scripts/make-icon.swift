import AppKit

// Draws the app icon: teal rounded plate, white memory chip, amber sparkles for "cleaned up".
// Writes Resources/AppIcon.icns. Usage: swift scripts/make-icon.swift (from the repo root)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 1024, height: 1024)  // draw in 1024-point space at any pixel size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS icon grid: 824pt plate centred in 1024, corner radius ~185.
    let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
    let path = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
    let drop = NSShadow()
    drop.shadowColor = NSColor.black.withAlphaComponent(0.3)
    drop.shadowOffset = NSSize(width: 0, height: -12)
    drop.shadowBlurRadius = 20
    NSGraphicsContext.saveGraphicsState()
    drop.set()
    NSColor.black.setFill(); path.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.68, alpha: 1),
               ending: NSColor(calibratedRed: 0.04, green: 0.36, blue: 0.42, alpha: 1))!
        .draw(in: path, angle: -90)

    func symbol(_ name: String, _ pt: CGFloat, _ color: NSColor, in box: NSRect, shadow: Bool) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
              let sym = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pt, weight: .semibold)
                  .applying(.init(paletteColors: [color]))) else { fatalError("missing symbol \(name)") }
        let s = min(box.width / sym.size.width, box.height / sym.size.height)
        let w = sym.size.width * s, h = sym.size.height * s
        NSGraphicsContext.saveGraphicsState()
        if shadow {
            let sh = NSShadow()
            sh.shadowColor = NSColor.black.withAlphaComponent(0.28)
            sh.shadowOffset = NSSize(width: 0, height: -10)
            sh.shadowBlurRadius = 22
            sh.set()
        }
        sym.draw(in: NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h),
                 from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
    }
    symbol("memorychip", 400, .white, in: NSRect(x: 222, y: 200, width: 520, height: 520), shadow: true)
    symbol("sparkles", 300, NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.30, alpha: 1),
           in: NSRect(x: 600, y: 590, width: 250, height: 250), shadow: true)

    // "LLM" inside the chip window.
    let font = NSFont.systemFont(ofSize: 132, weight: .heavy)
    let rounded = font.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 132) } ?? font
    let label = NSAttributedString(string: "LLM", attributes: [.font: rounded, .foregroundColor: NSColor.white, .kern: 4])
    let ls = label.size()
    label.draw(at: NSPoint(x: 482 - ls.width / 2, y: 460 - ls.height / 2))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! fm.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
try! render(1024).write(to: URL(fileURLWithPath: "Resources/AppIcon-1024.png"))
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
