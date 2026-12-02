// Tekent het app-icoon (1024×1024 PNG) met SF Symbols: een deurbel met een
// telefoon-badge op een blauwe macOS-tegel.
//   swift mac/Icon/make_icon.swift mac/Icon/icon_1024.png
import AppKit

let out = CommandLine.arguments.dropFirst().first ?? "icon_1024.png"
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    // Tegel volgens het macOS-raster: 824×824 met ~185 hoekstraal, gecentreerd.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let path = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    NSColor(calibratedRed: 0.10, green: 0.42, blue: 0.95, alpha: 1).setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [
        NSColor(calibratedRed: 0.27, green: 0.62, blue: 1.00, alpha: 1),
        NSColor(calibratedRed: 0.05, green: 0.33, blue: 0.86, alpha: 1),
    ])!.draw(in: path, angle: -90)

    func symbol(_ name: String, points: CGFloat, color: NSColor) -> NSImage {
        let cfg = NSImage.SymbolConfiguration(pointSize: points, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            .withSymbolConfiguration(cfg)!
    }

    // Deurbel, iets links-boven het midden.
    let bell = symbol("bell.fill", points: 430, color: .white)
    let b = bell.size
    bell.draw(in: NSRect(x: 512 - b.width / 2 - 40, y: 512 - b.height / 2 + 40,
                         width: b.width, height: b.height))

    // Telefoon-badge rechtsonder: witte cirkel met blauwe hoorn.
    let badge = NSRect(x: 590, y: 170, width: 270, height: 270)
    NSGraphicsContext.saveGraphicsState()
    let s2 = NSShadow()
    s2.shadowColor = NSColor.black.withAlphaComponent(0.25)
    s2.shadowBlurRadius = 14
    s2.shadowOffset = NSSize(width: 0, height: -6)
    s2.set()
    NSColor.white.setFill()
    NSBezierPath(ovalIn: badge).fill()
    NSGraphicsContext.restoreGraphicsState()
    let phone = symbol("phone.fill", points: 130,
                       color: NSColor(calibratedRed: 0.07, green: 0.38, blue: 0.92, alpha: 1))
    let p = phone.size
    phone.draw(in: NSRect(x: badge.midX - p.width / 2, y: badge.midY - p.height / 2,
                          width: p.width, height: p.height))
    return true
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: size, height: size)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("geschreven:", out)
