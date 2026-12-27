// Draws the app icon: two overlapping speakers. Usage: swift scripts/icon.swift <out.iconset>
import AppKit

let out = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: s, y: s)
    func rgb(_ v: UInt32) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    tile.addClip()
    NSGradient(starting: rgb(0x2C2C31), ending: rgb(0x141416))!.draw(in: tile, angle: -90)
    // Two speakers overlap; what they share is lit.
    func tilelet(_ x: CGFloat, _ y: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 336, height: 336), xRadius: 104, yRadius: 104) }
    let left = tilelet(252, 436), right = tilelet(436, 252)
    NSGradient(starting: rgb(0x35CDB8), ending: rgb(0x0F9D8A))!.draw(in: left, angle: -90)
    NSGradient(starting: rgb(0xFF9371), ending: rgb(0xE8663F))!.draw(in: right, angle: -90)
    left.addClip(); right.addClip()
    rgb(0xFFFFFF).setFill(); left.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for base in [16, 32, 128, 256, 512] {
    try draw(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try draw(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
