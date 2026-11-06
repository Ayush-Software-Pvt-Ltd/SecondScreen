import AppKit
import CoreGraphics
import VideoToolbox

/// Physical facts about the screen this Mac shows the stream on.
public struct PanelInfo: Sendable {
    public let displayID: CGDirectDisplayID
    public let nativePixelWidth: Int
    public let nativePixelHeight: Int
    public let millimeters: CGSize
    public let refreshRate: Double

    /// IODisplayModeInformation flag marking the panel's native resolution.
    static let nativeModeFlag: UInt32 = 0x0200_0000

    public static func current(screen: NSScreen? = NSScreen.main) -> PanelInfo {
        let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        let modes = allModes(displayID)
        let native = modes.filter { $0.ioFlags & nativeModeFlag != 0 }
            .max { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }
        let fallback = modes.filter { $0.width == $0.pixelWidth }.max { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }
        let current = CGDisplayCopyDisplayMode(displayID)
        let best = native ?? fallback ?? current
        let size = CGDisplayScreenSize(displayID)
        let refresh = current?.refreshRate ?? 60
        return PanelInfo(
            displayID: displayID,
            nativePixelWidth: best?.pixelWidth ?? 1920,
            nativePixelHeight: best?.pixelHeight ?? 1080,
            millimeters: size,
            refreshRate: refresh > 0 ? refresh : 60
        )
    }

    static func allModes(_ displayID: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return (CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode]) ?? []
    }

    /// The Retina mode that maps one framebuffer pixel to one panel pixel ("looks like" half the native size).
    public var pixelExactMode: CGDisplayMode? {
        Self.allModes(displayID)
            .filter { $0.pixelWidth == nativePixelWidth && $0.pixelHeight == nativePixelHeight && $0.isUsableForDesktopGUI() }
            .sorted { lhs, rhs in
                // Prefer HiDPI (2x) at the current refresh rate.
                let lhsScore = (lhs.width * 2 == lhs.pixelWidth ? 0 : 10) + (abs(lhs.refreshRate - refreshRate) < 1 ? 0 : 1)
                let rhsScore = (rhs.width * 2 == rhs.pixelWidth ? 0 : 10) + (abs(rhs.refreshRate - refreshRate) < 1 ? 0 : 1)
                return lhsScore < rhsScore
            }
            .first
    }

    public static func supportedCodecs() -> [String] {
        var codecs: [String] = []
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { codecs.append(VideoCodec.hevc.rawValue) }
        codecs.append(VideoCodec.h264.rawValue)
        return codecs
    }

    public func displayInfo() -> DisplayInfoMessage {
        DisplayInfoMessage(
            pixelWidth: nativePixelWidth,
            pixelHeight: nativePixelHeight,
            widthMillimeters: Double(millimeters.width),
            heightMillimeters: Double(millimeters.height),
            refreshRate: refreshRate,
            codecs: Self.supportedCodecs(),
            orientation: nativePixelWidth >= nativePixelHeight ? "landscape" : "portrait",
            audio: [AudioWireFormat.codec]
        )
    }
}

/// While streaming full screen, switches this Mac's display to the mode where one framebuffer pixel is one panel
/// pixel, so the stream (encoded at the panel's native resolution) is shown without any resampling.
/// Uses a per-app configuration: macOS restores the user's resolution automatically when we release it or quit.
@MainActor
public final class DisplayModeLock {
    private var engagedDisplay: CGDirectDisplayID?
    private let log = AppLog("DisplayMode")

    public init() {}

    public func engage(_ panel: PanelInfo) {
        guard engagedDisplay == nil, let target = panel.pixelExactMode else { return }
        if let current = CGDisplayCopyDisplayMode(panel.displayID),
           current.pixelWidth == target.pixelWidth, current.pixelHeight == target.pixelHeight {
            return // already pixel exact
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        CGConfigureDisplayWithDisplayMode(config, panel.displayID, target, nil)
        if CGCompleteDisplayConfiguration(config, .forAppOnly) == .success {
            engagedDisplay = panel.displayID
            log.info("Switched to pixel-exact mode \(target.width)x\(target.height) pt (\(target.pixelWidth)x\(target.pixelHeight) px)")
        } else {
            CGCancelDisplayConfiguration(config)
        }
    }

    public func release() {
        guard engagedDisplay != nil else { return }
        engagedDisplay = nil
        CGRestorePermanentDisplayConfiguration()
        log.info("Restored the user's display mode")
    }
}
