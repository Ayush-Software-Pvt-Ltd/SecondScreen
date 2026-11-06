import Foundation
import Observation
import ServiceManagement
import SecondScreenKit

enum AppRole: String {
    case host
    case display
}

/// User preferences, persisted in the profile's defaults.
@MainActor
@Observable
final class AppSettings {
    private let defaults = AppProfile.current.defaults

    var role: AppRole? {
        didSet { defaults.set(role?.rawValue, forKey: "role") }
    }

    var quality: QualityPreset {
        didSet { defaults.set(quality.rawValue, forKey: "quality") }
    }

    /// Display role: temporarily switch this Mac's screen to its native resolution while streaming.
    var pixelPerfect: Bool {
        didSet { defaults.set(pixelPerfect, forKey: "pixelPerfect") }
    }

    /// Host role: accept loopback connections from the Android emulator or `adb reverse` (developers).
    var allowLocalConnections: Bool {
        didSet { defaults.set(allowLocalConnections, forKey: "allowLocalConnections") }
    }

    var sharingEnabled: Bool {
        didSet { defaults.set(sharingEnabled, forKey: "sharingEnabled") }
    }

    /// Host role: the receiver (device id) that plays this Mac's sound whenever it is connected; nil keeps sound here.
    var soundDeviceId: String? {
        didSet { defaults.set(soundDeviceId, forKey: "soundDeviceId") }
    }

    private(set) var launchAtLogin: Bool = false

    init() {
        let options = LaunchOptions.current
        role = options.role.flatMap(AppRole.init(rawValue:)) ?? defaults.string(forKey: "role").flatMap(AppRole.init(rawValue:))
        quality = defaults.string(forKey: "quality").flatMap(QualityPreset.init(rawValue:)) ?? .balanced
        pixelPerfect = defaults.object(forKey: "pixelPerfect") as? Bool ?? true
        allowLocalConnections = defaults.bool(forKey: "allowLocalConnections")
        sharingEnabled = defaults.object(forKey: "sharingEnabled") as? Bool ?? true
        soundDeviceId = defaults.string(forKey: "soundDeviceId")
        launchAtLogin = SMAppService.mainApp.status == .enabled
        FileLog.shared.verbose = options.verbose || defaults.bool(forKey: "verboseLogging")
    }

    /// Only the regular (unnamed) profile registers as a login item; developer profiles never do.
    var canManageLoginItem: Bool { AppProfile.current.name == nil }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard canManageLoginItem else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            AppLog("Settings").error("Login item change failed: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Called once after the role was chosen: start at login by default so the Macs reconnect on their own.
    func enableLaunchAtLoginOnFirstRun() {
        guard canManageLoginItem, !defaults.bool(forKey: "didOfferLaunchAtLogin") else { return }
        defaults.set(true, forKey: "didOfferLaunchAtLogin")
        setLaunchAtLogin(true)
    }
}
