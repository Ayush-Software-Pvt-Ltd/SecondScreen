// Renders the SecondScreen app icon (macOS icon grid) into an .iconset folder.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit
import CoreGraphics

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func render(size: Int) -> CGImage {
    let s = CGFloat(size)
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: s / 1024, y: s / 1024)

    // Icon body per the macOS grid: 824 pt square inset by 100, continuous corners.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // Drop shadow under the tile.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
    context.addPath(bodyPath)
    context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.8, alpha: 1))
    context.fillPath()
    context.restoreGState()

    // Gradient fill.
    context.saveGState()
    context.addPath(bodyPath)
    context.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.displayP3)!, colors: [
        CGColor(red: 0.30, green: 0.62, blue: 1.00, alpha: 1),
        CGColor(red: 0.36, green: 0.31, blue: 0.94, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 160, y: 924), end: CGPoint(x: 864, y: 100), options: [])
    // Soft top highlight.
    let highlight = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.displayP3)!, colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.22),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.0),
    ] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(highlight, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 560), options: [])
    context.restoreGState()

    func screen(_ rect: CGRect, fill: CGColor, bezel: CGColor) {
        let outer = CGPath(roundedRect: rect, cornerWidth: 34, cornerHeight: 34, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: CGColor(gray: 0, alpha: 0.28))
        context.addPath(outer)
        context.setFillColor(bezel)
        context.fillPath()
        context.restoreGState()
        let inner = rect.insetBy(dx: 22, dy: 22)
        context.addPath(CGPath(roundedRect: inner, cornerWidth: 16, cornerHeight: 16, transform: nil))
        context.setFillColor(fill)
        context.fillPath()
    }

    // Back screen (the main Mac) and front screen (the second screen), overlapping.
    screen(CGRect(x: 196, y: 384, width: 440, height: 300),
           fill: CGColor(red: 0.80, green: 0.88, blue: 1.0, alpha: 1),
           bezel: CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    screen(CGRect(x: 388, y: 262, width: 440, height: 300),
           fill: CGColor(red: 0.20, green: 0.27, blue: 0.62, alpha: 1),
           bezel: CGColor(red: 1, green: 1, blue: 1, alpha: 1))

    // A window that spans both screens, showing the extended desktop.
    context.saveGState()
    let window = CGRect(x: 470, y: 330, width: 280, height: 168)
    context.addPath(CGPath(roundedRect: window, cornerWidth: 14, cornerHeight: 14, transform: nil))
    context.setFillColor(CGColor(red: 0.44, green: 0.70, blue: 1.0, alpha: 1))
    context.fillPath()
    context.addPath(CGPath(roundedRect: CGRect(x: 470, y: 466, width: 280, height: 32), cornerWidth: 14, cornerHeight: 14, transform: nil))
    context.setFillColor(CGColor(red: 0.66, green: 0.83, blue: 1.0, alpha: 1))
    context.fillPath()
    context.restoreGState()

    return context.makeImage()!
}

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, size) in sizes {
    let image = render(size: size)
    let rep = NSBitmapImageRep(cgImage: image)
    try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("\(name).png"))
}
print("Wrote \(output.path)")
