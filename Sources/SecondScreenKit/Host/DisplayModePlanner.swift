import CoreGraphics
import Foundation

/// A virtual display configuration derived from what the receiver's panel can show.
public struct VirtualDisplayLayout: Equatable, Sendable {
    public struct Mode: Equatable, Sendable {
        /// Size in points; the framebuffer is twice as large in each dimension (HiDPI).
        public let width: Int
        public let height: Int
    }

    /// The first mode is the default: it maps one virtual pixel to one receiver pixel.
    public let modes: [Mode]
    public let refreshRate: Double
    /// Same value for width and height so both orientations fit without recreating the display.
    public let maxPixels: Int
    public let sizeMillimeters: CGSize
    /// Size of the video stream: the receiver panel's native pixels (possibly capped).
    public let streamWidth: Int
    public let streamHeight: Int
}

public enum DisplayModePlanner {
    /// Largest stream we produce (HEVC level 5.1 luma picture size limit).
    static let maxStreamPixels = 8_912_896

    /// "Looks like" sizes relative to the native 2x size, similar to the choices macOS offers for built-in displays.
    static let scaleFactors: [Double] = [0.75, 0.875, 1.0, 1.1667, 1.3333]

    public static func layout(for info: DisplayInfoMessage, refreshRate: Double = 60) -> VirtualDisplayLayout {
        var pixelWidth = max(info.pixelWidth, 320)
        var pixelHeight = max(info.pixelHeight, 240)

        // Respect the receiver's decoder limits and our own encoder limit, keeping the aspect ratio.
        var scale = 1.0
        if let maxW = info.maxDecodeWidth, let maxH = info.maxDecodeHeight, maxW > 0, maxH > 0 {
            let fitsLandscape = min(Double(maxW) / Double(pixelWidth), Double(maxH) / Double(pixelHeight))
            let fitsRotated = min(Double(maxH) / Double(pixelWidth), Double(maxW) / Double(pixelHeight))
            scale = min(scale, max(fitsLandscape, fitsRotated))
        }
        let pixels = Double(pixelWidth * pixelHeight)
        if pixels * scale * scale > Double(maxStreamPixels) {
            scale = min(scale, (Double(maxStreamPixels) / pixels).squareRoot())
        }
        if scale < 1 {
            pixelWidth = Int(Double(pixelWidth) * scale)
            pixelHeight = Int(Double(pixelHeight) * scale)
        }
        // Encoders want even dimensions.
        pixelWidth &= ~1
        pixelHeight &= ~1

        let nativeWidth = pixelWidth / 2
        let nativeHeight = pixelHeight / 2

        var modes: [VirtualDisplayLayout.Mode] = [VirtualDisplayLayout.Mode(width: nativeWidth, height: nativeHeight)]
        for factor in scaleFactors where factor != 1.0 {
            let mode = bestMode(near: Double(nativeWidth) * factor, aspectWidth: pixelWidth, aspectHeight: pixelHeight)
            guard min(mode.width, mode.height) >= 400, max(mode.width, mode.height) >= 640, !modes.contains(mode) else { continue }
            modes.append(mode)
        }
        // Keep the default first, then the rest from largest text to most space.
        let rest = modes.dropFirst().sorted { $0.width < $1.width }
        modes = [modes[0]] + rest

        let largest = modes.map { max($0.width, $0.height) }.max() ?? max(nativeWidth, nativeHeight)
        let millimeters = CGSize(
            width: info.widthMillimeters > 10 ? info.widthMillimeters : Double(pixelWidth) / 220 * 25.4,
            height: info.heightMillimeters > 10 ? info.heightMillimeters : Double(pixelHeight) / 220 * 25.4
        )
        return VirtualDisplayLayout(
            modes: modes,
            refreshRate: refreshRate,
            maxPixels: largest * 2,
            sizeMillimeters: millimeters,
            streamWidth: pixelWidth,
            streamHeight: pixelHeight
        )
    }

    /// Finds a mode close to the target width whose height keeps the exact aspect ratio when possible.
    static func bestMode(near targetWidth: Double, aspectWidth: Int, aspectHeight: Int) -> VirtualDisplayLayout.Mode {
        let center = Int(targetWidth.rounded())
        var best: VirtualDisplayLayout.Mode?
        var bestScore = Double.infinity
        for width in stride(from: center - 24, through: center + 24, by: 1) where width > 0 && width % 2 == 0 {
            let exactHeight = Double(width) * Double(aspectHeight) / Double(aspectWidth)
            let height = Int(exactHeight.rounded())
            let aspectError = abs(exactHeight - Double(height))
            // Strongly prefer exact aspect, then even heights, then closeness to the target.
            let score = aspectError * 1000 + (height % 2 == 0 ? 0 : 50) + abs(Double(width) - targetWidth)
            if score < bestScore {
                bestScore = score
                best = VirtualDisplayLayout.Mode(width: width, height: height)
            }
        }
        return best ?? VirtualDisplayLayout.Mode(width: center, height: Int((Double(center) * Double(aspectHeight) / Double(aspectWidth)).rounded()))
    }
}
