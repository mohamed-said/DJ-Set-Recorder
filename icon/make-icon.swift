// Draws the app icon and writes AppIcon.icns beside this file:  swift icon/make-icon.swift
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// Drawn on a 1024-point canvas, whatever the size in pixels.
func icon(_ pixels: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let g = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    g.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    let centre = CGPoint(x: 512, y: 512)
    func gradient(_ colors: [CGColor]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    }
    func circle(_ radius: CGFloat) -> CGRect {
        CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
    }

    // The rounded square of macOS icons, with its soft shadow.
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                      cornerWidth: 186, cornerHeight: 186, transform: nil)
    g.saveGState()
    g.setShadow(offset: CGSize(width: 0, height: -12 * CGFloat(pixels) / 1024), blur: 28 * CGFloat(pixels) / 1024,
                color: color(0x000000, 0.35))
    g.addPath(tile); g.setFillColor(color(0x1C1C20)); g.fillPath()
    g.restoreGState()
    g.saveGState()
    g.addPath(tile); g.clip()
    g.drawLinearGradient(gradient([color(0x34343C), color(0x141418)]),
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // A waveform running into the record button from both sides: lows outermost, highs nearest.
    let heights: [CGFloat] = [120, 250, 180, 330, 230]
    let colors: [UInt32] = [0x5B9BFF, 0x5B9BFF, 0xF2A93B, 0xF2A93B, 0xE9E9F0]
    for (i, h) in heights.enumerated() {
        for x in [158 + CGFloat(i) * 46, 866 - CGFloat(i) * 46] {
            let bar = CGRect(x: x - 15, y: 512 - h / 2, width: 30, height: h)
            g.addPath(CGPath(roundedRect: bar, cornerWidth: 15, cornerHeight: 15, transform: nil))
        }
        g.setFillColor(color(colors[i])); g.fillPath()
    }

    // The record button.
    g.setFillColor(color(0x0E0E11)); g.fillEllipse(in: circle(150))
    g.setStrokeColor(color(0xE9E9F0, 0.9)); g.setLineWidth(18); g.strokeEllipse(in: circle(141))
    g.saveGState()
    g.addEllipse(in: circle(100)); g.clip()
    g.drawLinearGradient(gradient([color(0xFF6B5E), color(0xD6231B)]),
                         start: CGPoint(x: 512, y: 612), end: CGPoint(x: 512, y: 412), options: [])
    g.restoreGState()
    g.restoreGState()

    return NSBitmapImageRep(cgImage: g.makeImage()!).representation(using: .png, properties: [:])!
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: set) }
for size in [16, 32, 128, 256, 512] {
    try icon(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", folder.appendingPathComponent("AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
guard tool.terminationStatus == 0 else { fatalError("iconutil failed") }
if CommandLine.arguments.count > 1 { try icon(1024).write(to: URL(fileURLWithPath: CommandLine.arguments[1])) }
