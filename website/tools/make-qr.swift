// Writes a QR code as a crisp, minimal SVG using Core Image's built-in generator.
//   swift website/tools/make-qr.swift <url> <output.svg>
import CoreImage
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: make-qr.swift <url> <output.svg>\n".data(using: .utf8)!)
    exit(1)
}
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(Data(args[1].utf8), forKey: "inputMessage")
filter.setValue("M", forKey: "inputCorrectionLevel")
let image = filter.outputImage!
let size = Int(image.extent.width)
let context = CIContext()
var pixels = [UInt8](repeating: 0, count: size * size * 4)
context.render(image, toBitmap: &pixels, rowBytes: size * 4, bounds: image.extent,
               format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
// Core Image adds a 1-module quiet zone; keep it and let CSS add the rest.
var path = ""
for y in 0..<size {
    var x = 0
    while x < size {
        if pixels[(y * size + x) * 4] < 128 {
            let start = x
            while x < size && pixels[(y * size + x) * 4] < 128 { x += 1 }
            path += "M\(start) \(y)h\(x - start)v1h-\(x - start)z"
        } else {
            x += 1
        }
    }
}
let svg = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(size) \(size)" shape-rendering="crispEdges"><path d="\(path)"/></svg>

"""
try! svg.write(toFile: args[2], atomically: true, encoding: .utf8)
print("\(args[2]): \(size)x\(size) modules")
