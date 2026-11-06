@preconcurrency import CUSBAccessory
import Foundation

/// An Android device on USB that supports Android Open Accessory.
public struct USBAndroidDevice: Sendable, Equatable {
    /// Stable key for remembering the user's decision (USB serial number, or vendor/product/name as fallback).
    public let key: String
    public let name: String
    public let vendorID: UInt16
    public let productID: UInt16
}

/// Finds Android devices on USB, switches approved ones into accessory mode and opens their bulk pipes.
///
/// Probing ("get protocol") is a harmless control request with no visible effect on the device. Switching is
/// only done for devices the user approved, because accessory mode replaces the device's normal USB functions
/// (file transfer) until it is unplugged.
final class USBAccessoryManager: @unchecked Sendable {
    enum Decision {
        case allow
        case deny
        case ask
    }

    private let queue = DispatchQueue(label: "app.secondscreen.usb", qos: .userInitiated)
    private let log = AppLog("USB")
    private let hostSerial: String
    private var monitor: SSUSBMonitor?
    private var devices: [UInt64: SSUSBDevice] = [:]
    private var streams: [UInt64: USBAccessoryStream] = [:]
    private var recentlySwitched: [UInt32: Date] = [:]
    /// Accessory-mode devices that appeared and are waiting for a decision.
    private var pendingAccessories: [String: SSUSBDevice] = [:]
    /// Normal-mode devices waiting for a decision.
    private var pendingSwitches: [String: SSUSBDevice] = [:]

    /// Asked (on the USB queue) whether a device may be used. `.ask` means the user is being asked and
    /// `resolve(key:allowed:)` will be called later.
    var decide: ((USBAndroidDevice) -> Decision)?
    /// Called with every opened accessory stream.
    var onAccessory: ((USBAccessoryStream, USBAndroidDevice) -> Void)?

    init(hostSerial: String) {
        self.hostSerial = hostSerial
    }

    func start() {
        queue.async { [self] in
            guard monitor == nil else { return }
            let monitor = SSUSBMonitor(
                queue: queue,
                added: { [weak self] device in self?.added(device) },
                removed: { [weak self] entryID in self?.removed(entryID) }
            )
            if monitor.start() {
                self.monitor = monitor
                log.info("Watching USB for Android tablets")
            } else {
                log.error("Could not start USB monitoring")
            }
        }
    }

    func stop() {
        queue.async { [self] in
            monitor?.stop()
            monitor = nil
            streams.values.forEach { $0.close() }
            streams.removeAll()
            devices.removeAll()
        }
    }

    /// The user's answer for a device that was reported with `.ask`.
    func resolve(key: String, allowed: Bool) {
        queue.async { [self] in
            if let device = pendingSwitches.removeValue(forKey: key), allowed {
                switchToAccessory(device)
            }
            if let device = pendingAccessories.removeValue(forKey: key), allowed {
                openAccessory(device, attempt: 0)
            }
        }
    }

    private func info(for device: SSUSBDevice) -> USBAndroidDevice {
        // Android reports the same manufacturer, model and serial in normal and accessory mode.
        let parts = [device.manufacturerName, device.productName].filter { !$0.isEmpty }
        let name = parts.isEmpty ? "Android tablet" : parts.joined(separator: " ")
        let key = device.serialNumber.isEmpty
            ? String(format: "usb:%04x:%04x:%@", device.vendorID, device.productID, device.productName)
            : "usb:\(device.serialNumber)"
        return USBAndroidDevice(key: key, name: name, vendorID: device.vendorID, productID: device.productID)
    }

    private func added(_ device: SSUSBDevice) {
        devices[device.registryEntryID] = device
        if device.isAccessoryMode {
            log.info("Accessory-mode device appeared: \(device)")
            // Give the device a moment to finish configuring its interfaces.
            queue.asyncAfter(deadline: .now() + 0.3) { [self] in
                guard devices[device.registryEntryID] != nil else { return }
                let info = info(for: device)
                let switchedByUs = recentlySwitched.contains { Date().timeIntervalSince($0.value) < 15 }
                switch switchedByUs ? .allow : (decide?(info) ?? .ask) {
                case .allow: openAccessory(device, attempt: 0)
                case .deny: break
                case .ask: pendingAccessories[info.key] = device
                }
            }
            return
        }
        // Probe after the device settled, so its interfaces are published.
        queue.asyncAfter(deadline: .now() + 0.8) { [self] in
            guard devices[device.registryEntryID] != nil, device.isAccessoryCandidate else { return }
            if let last = recentlySwitched[device.locationID], Date().timeIntervalSince(last) < 10 { return }
            let version = device.queryAccessoryProtocol()
            guard version >= 1 else { return }
            let info = info(for: device)
            log.info("Android device found: \(device), AOA v\(version)")
            switch decide?(info) ?? .ask {
            case .allow: switchToAccessory(device)
            case .deny: log.info("Ignoring \(info.name) (not allowed)")
            case .ask: pendingSwitches[info.key] = device
            }
        }
    }

    private func switchToAccessory(_ device: SSUSBDevice) {
        let strings: [(SSAccessoryStringIndex, String)] = [
            (.manufacturer, "SecondScreen"),
            (.model, "SecondScreen Display"),
            (.description, "Use this tablet as a second screen for your Mac"),
            (.version, "1"),
            // Shown by Android when the app is not installed; left empty rather than pointing at a guessed URL.
            (.URI, ""),
            (.serial, hostSerial),
        ]
        for (index, value) in strings where !device.sendAccessoryString(value, index: index) {
            log.error("Device rejected accessory identification (\(index.rawValue))")
            return
        }
        recentlySwitched[device.locationID] = Date()
        if device.startAccessoryMode() {
            log.info("Asked \(device.productName) to switch to accessory mode")
        } else {
            log.error("Device refused to start accessory mode")
        }
    }

    private func openAccessory(_ device: SSUSBDevice, attempt: Int) {
        guard devices[device.registryEntryID] != nil, streams[device.registryEntryID] == nil else { return }
        do {
            let pipe = try device.openAccessoryPipe()
            let info = info(for: device)
            let stream = USBAccessoryStream(pipe: pipe, description: "USB \(device.manufacturerName) \(device.serialNumber)")
            let entryID = device.registryEntryID
            stream.onFinished = { [weak self] in
                guard let self else { return }
                // While the tablet stays attached, keep a pipe open for its app to (re)connect to.
                self.queue.asyncAfter(deadline: .now() + 1) {
                    guard self.streams[entryID] === stream else { return }
                    self.streams[entryID] = nil
                    self.openAccessory(device, attempt: 0)
                }
            }
            streams[device.registryEntryID] = stream
            log.info("Accessory pipes open (packet sizes in \(pipe.maxPacketSizeIn), out \(pipe.maxPacketSizeOut))")
            onAccessory?(stream, info)
        } catch {
            // Keep trying for as long as the tablet stays attached (it may be busy re-enumerating).
            if attempt == 8 {
                log.error("Could not open accessory yet: \(error.localizedDescription); still trying")
            }
            let delay = min(0.25 * Double(attempt + 1), 2.0)
            queue.asyncAfter(deadline: .now() + delay) { [self] in openAccessory(device, attempt: attempt + 1) }
        }
    }

    private func removed(_ entryID: UInt64) {
        if let device = devices.removeValue(forKey: entryID) {
            log.info("USB device removed: \(device)")
            let key = info(for: device).key
            pendingSwitches.removeValue(forKey: key)
            pendingAccessories.removeValue(forKey: key)
        }
        streams.removeValue(forKey: entryID)?.close()
    }
}
