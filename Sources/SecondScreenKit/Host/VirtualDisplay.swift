import CoreGraphics
@preconcurrency import CVirtualDisplay
import Foundation

public enum VirtualDisplayError: Error, CustomStringConvertible {
    case unsupported
    case creationFailed(String)
    case modesRejected

    public var description: String {
        switch self {
        case .unsupported: "This version of macOS does not support virtual displays."
        case .creationFailed(let reason): "Could not create the virtual display: \(reason)"
        case .modesRejected: "macOS rejected the display modes."
        }
    }
}

/// A virtual monitor that macOS treats like a real external display.
public final class VirtualDisplay: @unchecked Sendable {
    public static var isSupported: Bool { SSVirtualDisplay.isSupported() }

    /// Vendor ID shown in System Settings ("SS").
    static let vendorID: UInt32 = 0x5353

    public let displayID: CGDirectDisplayID
    public private(set) var layout: VirtualDisplayLayout
    private let display: SSVirtualDisplay
    private static let callbackQueue = DispatchQueue(label: "app.secondscreen.virtualdisplay")

    /// - Parameters:
    ///   - serial: stable per receiver, so macOS remembers arrangement and resolution for each one.
    ///   - productID: distinguishes Mac receivers from Android receivers.
    public init(name: String, serial: UInt32, productID: UInt32, layout: VirtualDisplayLayout, onTerminated: @escaping @Sendable () -> Void) throws {
        guard Self.isSupported else { throw VirtualDisplayError.unsupported }
        do {
            display = try SSVirtualDisplay(
                name: name,
                vendorID: Self.vendorID,
                productID: productID,
                serialNumber: serial,
                sizeInMillimeters: layout.sizeMillimeters,
                maxPixelsWide: UInt32(layout.maxPixels),
                maxPixelsHigh: UInt32(layout.maxPixels),
                queue: Self.callbackQueue,
                terminationHandler: onTerminated
            )
        } catch {
            throw VirtualDisplayError.creationFailed(error.localizedDescription)
        }
        displayID = display.displayID
        self.layout = layout
        guard apply(layout) else {
            display.invalidate()
            throw VirtualDisplayError.modesRejected
        }
    }

    @discardableResult
    public func apply(_ newLayout: VirtualDisplayLayout) -> Bool {
        let modes = newLayout.modes.map {
            SSVirtualDisplayMode(width: UInt($0.width), height: UInt($0.height), refreshRate: newLayout.refreshRate)
        }
        let ok = display.apply(modes, hiDPI: true)
        if ok { layout = newLayout }
        return ok
    }

    public func invalidate() {
        display.invalidate()
    }

    deinit {
        display.invalidate()
    }

    /// Stable 32-bit serial derived from a device identifier.
    public static func serial(for deviceId: String) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in deviceId.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash == 0 ? 1 : hash
    }
}

extension SSVirtualDisplay: @retroactive @unchecked Sendable {}
