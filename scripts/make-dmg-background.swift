// Renders the disk image background (light, with an arrow and a hint) at 1x and 2x.
//   swift scripts/make-dmg-background.swift <output-dir>   -> background.png, background@2x.png
//   args: <out-dir> <width> <height> <appX> <appsX> <iconY from top> <iconSize>   (points; icon centres)
// Defaults match the constants in scripts/build-dmg.sh, which passes them explicitly.
import AppKit

let args = CommandLine.arguments
func arg(_ i: Int, _ d: Int) -> Int { args.count > i ? Int(args[i]) ?? d : d }
let outDir = args.count > 1 ? args[1] : "."
let width = arg(2, 540), height = arg(3, 380)
let appX = CGFloat(arg(4, 150)), appsX = CGFloat(arg(5, 390))
let iconY = CGFloat(arg(6, 170)), iconSize = CGFloat(arg(7, 128))

func render(scale: Int, to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale, pixelsHigh: height * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)   // 144 dpi for the 2x rep
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Soft white to very light gray vertical gradient.
    let space = CGColorSpaceCreateDeviceRGB()
    let gradient = CGGradient(colorsSpace: space, colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        CGColor(red: 0.93, green: 0.93, blue: 0.94, alpha: 1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: .zero, options: [])

    // Thin gray arrow on the icon centre line (y flipped: Finder y is from the top).
    let y: CGFloat = CGFloat(height) - iconY
    let gap: CGFloat = 20
    let x1 = appX + iconSize / 2 + gap, x2 = appsX - iconSize / 2 - gap - 1   // +1: round tip overshoot
    let gray = CGColor(red: 0.50, green: 0.51, blue: 0.54, alpha: 1)
    ctx.setStrokeColor(gray)
    ctx.setLineWidth(2)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: x1, y: y))
    ctx.addLine(to: CGPoint(x: x2, y: y))
    ctx.move(to: CGPoint(x: x2 - 13, y: y + 11))
    ctx.addLine(to: CGPoint(x: x2 + 1, y: y))
    ctx.addLine(to: CGPoint(x: x2 - 13, y: y - 11))
    ctx.strokePath()

    // Hint text.
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let text = NSAttributedString(string: "Drag SecondScreen to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 13, weight: .regular),
        .foregroundColor: NSColor(calibratedRed: 0.55, green: 0.541, blue: 0.557, alpha: 1),
        .paragraphStyle: style])
    text.draw(in: NSRect(x: 0, y: 62, width: CGFloat(width), height: 20))

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

render(scale: 1, to: "\(outDir)/background.png")
render(scale: 2, to: "\(outDir)/background@2x.png")
