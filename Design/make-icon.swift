// Usage (from the project root):
//   swift Design/make-icon.swift Design/icon-source.png build/AppIcon.iconset
//   iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
//
// Takes a full-bleed square artwork image, clips it to Apple's continuous-curvature
// macOS app icon squircle (824pt body on a 1024pt canvas with subtle inner rim highlight
// and soft drop shadow), and writes every AppIcon.iconset size plus Design/icon-1024.png.
import AppKit
import SwiftUI

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("usage: swift Design/make-icon.swift <icon-source.png> <output.iconset>\n", stderr)
    exit(2)
}
guard let srcImage = NSImage(contentsOfFile: args[1]),
      let body = srcImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("error: failed to load source image at \(args[1])\n", stderr)
    exit(1)
}
let outDir = URL(fileURLWithPath: args[2])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// Render a square macOS icon: 824pt continuous-squircle body on a 1024pt canvas with soft drop shadow.
func render(_ size: Int) -> Data {
    let s = CGFloat(size) / 1024.0
    let bodyRect = CGRect(x: 100.0 * s, y: 100.0 * s, width: 824.0 * s, height: 824.0 * s)
    let cornerRadius = 185.4 * s
    let squirclePath = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .path(in: bodyRect)
        .cgPath

    // Step 1: clip artwork to continuous squircle + subtle inner edge highlight
    let maskedRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: maskedRep)
    let mctx = NSGraphicsContext.current!.cgContext
    mctx.interpolationQuality = .high
    mctx.addPath(squirclePath)
    mctx.clip()
    mctx.draw(body, in: bodyRect)

    // Subtle inner rim (clipped inside the squircle so outer silhouette stays razor-sharp)
    mctx.addPath(squirclePath)
    mctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
    mctx.setLineWidth(max(1.0, 3.0 * s))
    mctx.strokePath()
    mctx.addPath(squirclePath)
    mctx.setStrokeColor(NSColor.black.withAlphaComponent(0.08).cgColor)
    mctx.setLineWidth(max(0.5, 1.5 * s))
    mctx.strokePath()
    NSGraphicsContext.restoreGraphicsState()

    // Step 2: composite masked squircle with soft macOS drop shadow
    let finalRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: finalRep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.interpolationQuality = .high
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12.0 * s), blur: 28.0 * s,
        color: NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.draw(maskedRep.cgImage!, in: CGRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()

    return finalRep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try render(pt * scale).write(to: outDir.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
    .write(to: outDir.appendingPathComponent("Contents.json"))
try render(1024).write(to: URL(fileURLWithPath: "Design/icon-1024.png"))
print("done")
