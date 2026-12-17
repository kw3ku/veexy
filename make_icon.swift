// Draws the Veexy app icon (1024x1024 PNG): a fox made from two video clips that cross.
// Usage: swift make_icon.swift out.png
import AppKit

let side = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
ctx.translateBy(x: 0, y: 1024)  // measure from the top
ctx.scaleBy(x: 1, y: -1)

func color(_ hex: Int) -> CGColor {
    CGColor(
        srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
        blue: CGFloat(hex & 255) / 255, alpha: 1)
}
func fill(_ path: CGPath, _ hex: Int) {
    ctx.addPath(path)
    ctx.setFillColor(color(hex))
    ctx.fillPath()
}

// Rounded-square background, sized to the standard macOS icon grid.
let plate = CGMutablePath()
plate.addLines(
    between: (0..<240).map { i in
        let a = 2 * Double.pi * Double(i) / 240
        func at(_ v: Double) -> Double { 512 + 412 * (v < 0 ? -1 : 1) * pow(abs(v), 0.4) }
        return CGPoint(x: at(cos(a)), y: at(sin(a)))
    })
plate.closeSubpath()
fill(plate, 0xF7F0E3)

// One clip, and its mirror image. Where they cross is the snout.
func clip(mirrored: Bool) -> CGPath {
    let points = [(270, 282), (446, 424), (600, 690), (512, 766), (424, 690), (262, 506)]
    let path = CGMutablePath()
    path.addLines(between: points.map { CGPoint(x: mirrored ? 1024 - $0.0 : $0.0, y: $0.1) })
    path.closeSubpath()
    return path.union(
        path.copy(strokingWithWidth: 44, lineCap: .round, lineJoin: .round, miterLimit: 10))
}
let left = clip(mirrored: false), right = clip(mirrored: true)
fill(left, 0xFF7B1F)
fill(right, 0xFF4F7B)
fill(left.intersection(right), 0x2C1A52)

// One eye open, one winking.
ctx.setFillColor(color(0x2C1A52))
ctx.fillEllipse(in: CGRect(x: 335, y: 455, width: 62, height: 62))
ctx.move(to: CGPoint(x: 624, y: 494))
ctx.addQuadCurve(to: CGPoint(x: 692, y: 494), control: CGPoint(x: 658, y: 458))
ctx.setStrokeColor(color(0x2C1A52))
ctx.setLineWidth(26)
ctx.setLineCap(.round)
ctx.strokePath()

let out = CommandLine.arguments.dropFirst().first ?? "icon.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
