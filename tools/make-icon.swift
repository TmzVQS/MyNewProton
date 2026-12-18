// Draws the app icon (1024 px) and writes Resources/AppIcon.icns via iconutil.
// Usage: swift tools/make-icon.swift
import AppKit

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// Rounded square with the macOS margin.
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let path = CGPath(roundedRect: rect, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.28).cgColor)
ctx.addPath(path)
ctx.setFillColor(NSColor.black.cgColor)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(path)
ctx.clip()
let colors = [NSColor(red: 0.62, green: 0.45, blue: 1.0, alpha: 1).cgColor,
              NSColor(red: 0.36, green: 0.20, blue: 0.90, alpha: 1).cgColor,
              NSColor(red: 0.22, green: 0.11, blue: 0.62, alpha: 1).cgColor] as CFArray
let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
// soft highlight
let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                      colors: [NSColor.white.withAlphaComponent(0.22).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray,
                      locations: [0, 1])!
ctx.drawRadialGradient(glow, startCenter: CGPoint(x: rect.minX + 220, y: rect.maxY - 160), startRadius: 0,
                       endCenter: CGPoint(x: rect.minX + 220, y: rect.maxY - 160), endRadius: 620, options: [])
ctx.restoreGState()

func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
}

let cloud = symbol("cloud.fill", pointSize: 440, weight: .regular)
let cloudSize = cloud.size
cloud.draw(in: CGRect(x: (size - cloudSize.width) / 2, y: (size - cloudSize.height) / 2 + 30,
                      width: cloudSize.width, height: cloudSize.height))

// Lock badge cut into the cloud.
let badgeCenter = CGPoint(x: size / 2, y: size / 2 - 10)
let lock = symbol("lock.fill", pointSize: 190, weight: .semibold)
let tinted = NSImage(size: lock.size)
tinted.lockFocus()
lock.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
NSColor(red: 0.36, green: 0.20, blue: 0.90, alpha: 1).set()
CGRect(origin: .zero, size: lock.size).fill(using: .sourceAtop)
tinted.unlockFocus()
tinted.draw(in: CGRect(x: badgeCenter.x - lock.size.width / 2, y: badgeCenter.y - lock.size.height / 2 - 20,
                       width: lock.size.width, height: lock.size.height))
image.unlockFocus()

let fm = FileManager.default
let iconset = URL(fileURLWithPath: "build-icon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = base * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! rep.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try! task.run()
task.waitUntilExit()
try? fm.removeItem(at: iconset)
print("✓ Resources/AppIcon.icns")
