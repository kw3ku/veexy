// Draws the Veexy app icon (1024x1024 PNG). Usage: swift make_icon.swift out.png
import AppKit

let side = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Rounded-square background, sized to the standard macOS icon grid.
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: plate, xRadius: 186, yRadius: 186)
let top = NSColor(red: 0.30, green: 0.56, blue: 1.00, alpha: 1)
let bottom = NSColor(red: 0.16, green: 0.27, blue: 0.80, alpha: 1)
NSGradient(starting: top, ending: bottom)!.draw(in: shape, angle: -90)

// Three video frames in a row; the middle one is larger and carries a play triangle.
func frame(_ rect: NSRect, alpha: CGFloat) {
    NSColor.white.withAlphaComponent(alpha).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 44, yRadius: 44).fill()
}
frame(NSRect(x: 176, y: 392, width: 190, height: 240), alpha: 0.72)
frame(NSRect(x: 658, y: 392, width: 190, height: 240), alpha: 0.72)
frame(NSRect(x: 332, y: 332, width: 360, height: 360), alpha: 1)

let play = NSBezierPath()
play.move(to: NSPoint(x: 468, y: 432))
play.line(to: NSPoint(x: 468, y: 592))
play.line(to: NSPoint(x: 598, y: 512))
play.close()
play.lineJoinStyle = .round
play.lineWidth = 28
NSColor(red: 0.20, green: 0.36, blue: 0.88, alpha: 1).set()
play.fill()
play.stroke()

NSGraphicsContext.current?.flushGraphics()
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
