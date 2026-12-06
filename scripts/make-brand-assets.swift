// Generates every product icon from public/logo.png (the single brand source):
//   assets/brand/logo-mark.png        transparent, tightly cropped square (1024)
//   assets/brand/logo-mark-256.rgba   256×256 straight-alpha RGBA bytes (Windows pet renderer, no image decoder needed)
//   macos/Sources/TokPulse/Resources/logo-mark.png, macos/dist/AppIcon.icns
//   windows/src/TokPulse.App/Assets/TokPulse.ico, windows/src/TokPulse.Win32/logo-mark-256.rgba
// Run: swift scripts/make-brand-assets.swift   (from the repo root)
import AppKit

let root = FileManager.default.currentDirectoryPath
let src = NSImage(contentsOfFile: root + "/public/logo.png")!
let rep = src.representations.first as! NSBitmapImageRep

// 1. bounding box of the visible mark (ignore the faint outer glow)
var minX = rep.pixelsWide, minY = rep.pixelsHigh, maxX = 0, maxY = 0
for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) } }
let side = max(maxX - minX, maxY - minY) + 24
let cx = (minX + maxX) / 2, cy = (minY + maxY) / 2
let crop = NSRect(x: cx - side / 2, y: rep.pixelsHigh - (cy + side / 2), width: side, height: side)   // AppKit origin bottom-left

func render(_ px: Int, _ draw: (NSRect) -> Void) -> NSBitmapImageRep {
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                             isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw(NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    return r
}
func mark(in r: NSRect) { src.draw(in: r, from: crop, operation: .sourceOver, fraction: 1) }
func png(_ r: NSBitmapImageRep) -> Data { r.representation(using: .png, properties: [:])! }
func write(_ d: Data, _ path: String) {
    try? FileManager.default.createDirectory(atPath: (root + "/" + path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! d.write(to: URL(fileURLWithPath: root + "/" + path))
}

// 2. transparent mark
let mark1024 = png(render(1024) { mark(in: $0) })
write(mark1024, "assets/brand/logo-mark.png")
let mark256 = png(render(256) { mark(in: $0) })   // panel/menubar need ≤ 72 px
write(mark256, "macos/Sources/TokPulse/Resources/logo-mark.png")
write(mark256, "windows/src/TokPulse.App/Assets/logo-mark.png")

// 3. raw RGBA 256 (straight alpha, row-major, top row first)
let r256 = render(256) { mark(in: $0) }
var raw = Data(capacity: 256 * 256 * 4)
for y in 0..<256 { for x in 0..<256 {
    let c = r256.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
    raw.append(contentsOf: [UInt8(c.redComponent * 255), UInt8(c.greenComponent * 255), UInt8(c.blueComponent * 255), UInt8(c.alphaComponent * 255)])
} }
write(raw, "assets/brand/logo-mark-256.rgba")
write(raw, "windows/src/TokPulse.Win32/logo-mark-256.rgba")

// 4. app icon: soft white squircle tile + mark (macOS icon grid: 824/1024 tile)
func appIcon(_ px: Int) -> NSBitmapImageRep {
    render(px) { r in
        let s = CGFloat(px)
        let tile = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
        let path = NSBezierPath(roundedRect: tile, xRadius: s * 0.18, yRadius: s * 0.18)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.22); sh.shadowBlurRadius = s * 0.025; sh.shadowOffset = NSSize(width: 0, height: -s * 0.01)
        sh.set()
        NSGradient(colors: [NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), NSColor(srgbRed: 0.95, green: 0.95, blue: 0.93, alpha: 1)])!.draw(in: path, angle: -90)
        NSGraphicsContext.restoreGraphicsState()
        mark(in: tile.insetBy(dx: s * 0.06, dy: s * 0.06))
    }
}
let iconset = root + "/macos/dist/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! png(appIcon(px)).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(name).png"))
}

// 5. Windows .ico (PNG-compressed entries)
var entries: [(Int, Data)] = [16, 24, 32, 48, 64, 256].map { ($0, png(appIcon($0))) }
var ico = Data([0, 0, 1, 0, UInt8(entries.count), 0])
var offset = 6 + 16 * entries.count
for (px, d) in entries {
    ico.append(contentsOf: [UInt8(px % 256), UInt8(px % 256), 0, 0, 1, 0, 32, 0])
    withUnsafeBytes(of: UInt32(d.count).littleEndian) { ico.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(offset).littleEndian) { ico.append(contentsOf: $0) }
    offset += d.count
}
for (_, d) in entries { ico.append(d) }
write(ico, "windows/src/TokPulse.App/Assets/TokPulse.ico")
print("brand assets generated from public/logo.png (crop \(Int(crop.width))px)")
