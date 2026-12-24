// Draws AppIcon.icns: the menu bar glyph on a light rounded square.
//   swiftc tools/icon.swift -o build/icon && build/icon
import AppKit

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px), inset = s * 0.1, side = s - inset * 2
    let plate = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: side, height: side),
                             xRadius: side * 0.225, yRadius: side * 0.225)
    NSColor(white: 0.965, alpha: 1).setFill()
    plate.fill()
    NSColor(white: 0, alpha: 0.12).setStroke()
    plate.lineWidth = max(1, s / 512)
    plate.stroke()

    // The 16 pt glyph, scaled to sit in the middle of the plate.
    let u = side * 0.62 / 16, ox = inset + side * 0.19 + u * 0.5, oy = inset + side * 0.19 + u * 2
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: ox + x * u, y: oy + y * u) }
    NSColor(white: 0, alpha: 0.85).set()
    let arc = NSBezierPath()
    arc.appendArc(withCenter: p(7.5, 5.5), radius: 5 * u, startAngle: 180, endAngle: 0, clockwise: true)
    arc.move(to: p(10.2, 7.3)); arc.line(to: p(12.5, 4.8)); arc.line(to: p(14.8, 7.3))
    arc.lineWidth = 1.5 * u; arc.lineCapStyle = .round; arc.lineJoinStyle = .round
    arc.stroke()
    NSBezierPath(ovalIn: NSRect(origin: p(5.75, 2.75), size: NSSize(width: 3.5 * u, height: 3.5 * u))).fill()
    return rep.representation(using: .png, properties: [:])!
}

let set = URL(fileURLWithPath: "build/AppIcon.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", "AppIcon.icns"]
try tool.run(); tool.waitUntilExit()
