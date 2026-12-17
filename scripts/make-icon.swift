// Regenerates Resources/AppIcon.icns: swift scripts/make-icon.swift
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

// Draws on a 1024 point canvas with the standard macOS icon margins.
func draw(scale: CGFloat) {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    // Shadows ignore the context transform, so scale them explicitly.
    let shadow = NSShadow()
    shadow.shadowColor = color(0x0D1B42, 0.3)
    shadow.shadowBlurRadius = 24 * scale
    shadow.shadowOffset = NSSize(width: 0, height: -10 * scale)
    shadow.set()
    color(0xE9EEF5).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    NSGradient(colors: [color(0xC3DCF6), color(0xF5F8FC)])!.draw(in: tile, angle: 115)
    func wave(_ left: CGFloat, _ dip: CGFloat, _ right: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 100, y: left))
        path.curve(to: NSPoint(x: 924, y: right), controlPoint1: NSPoint(x: 330, y: dip), controlPoint2: NSPoint(x: 600, y: dip))
        path.line(to: NSPoint(x: 924, y: 100))
        path.line(to: NSPoint(x: 100, y: 100))
        path.close()
        return path
    }
    color(0xB9D9F7, 0.75).setFill()
    wave(400, 210, 620).fill()
    NSGradient(colors: [color(0xA6D0F8), color(0x4A9DEB)])!.draw(in: wave(300, 150, 480), angle: 0)
    NSGraphicsContext.restoreGraphicsState()

    // The same screen and phone mark as DeskMark in the sidebar.
    let screen = NSBezierPath(roundedRect: NSRect(x: 254, y: 430, width: 448, height: 320), xRadius: 78, yRadius: 78)
    color(0xFFFFFF, 0.7).setFill()
    screen.fill()
    screen.lineWidth = 60
    color(0xD42A68).setStroke()
    screen.stroke()
    let phone = NSRect(x: 554, y: 264, width: 248, height: 366)
    color(0xEAF3FC).setFill()
    NSBezierPath(roundedRect: phone.insetBy(dx: -30, dy: -30), xRadius: 96, yRadius: 96).fill()
    color(0xD42A68).setFill()
    NSBezierPath(roundedRect: phone, xRadius: 68, yRadius: 68).fill()
}

let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("MirrorDesk-" + UUID().uuidString + ".iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        NSGraphicsContext.current?.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        draw(scale: CGFloat(pixels) / 1024)
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: iconset.appendingPathComponent(name))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
precondition(tool.terminationStatus == 0, "iconutil failed")
