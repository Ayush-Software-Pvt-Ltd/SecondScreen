import Foundation

/// Where this instance keeps its state.
///
/// Normally there is one profile per user. Developers can run several instances side by side
/// (for example a host and a display on the same Mac) with `--profile <name>`.
public struct AppProfile: Sendable {
    public let name: String?
    public let supportDirectory: URL
    public let logsDirectory: URL
    public let defaultsSuiteName: String?

    public static let current = AppProfile(name: LaunchOptions.current.profile)

    public init(name: String?) {
        self.name = name
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let logs = fileManager.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
        if let name, !name.isEmpty {
            supportDirectory = appSupport.appendingPathComponent("SecondScreen/Profiles/\(name)", isDirectory: true)
            logsDirectory = logs.appendingPathComponent("SecondScreen/\(name)", isDirectory: true)
            defaultsSuiteName = "app.secondscreen.profile.\(name)"
        } else {
            supportDirectory = appSupport.appendingPathComponent("SecondScreen", isDirectory: true)
            logsDirectory = logs.appendingPathComponent("SecondScreen", isDirectory: true)
            defaultsSuiteName = nil
        }
    }

    public var defaults: UserDefaults {
        if let defaultsSuiteName, let suite = UserDefaults(suiteName: defaultsSuiteName) {
            return suite
        }
        return .standard
    }

    /// Creates the support directory with owner-only permissions.
    public func ensureSupportDirectory() throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

/// Command line options. Only `--profile`, `--role` and `--windowed` are meant for regular use;
/// the rest exist for development and automated end-to-end tests.
public struct LaunchOptions: Sendable {
    public var profile: String?
    public var role: String?
    public var windowed = false
    public var localTCP = false
    public var testPattern = false
    public var frameDumpDirectory: String?
    public var autoAccept = false
    public var verbose = false
    /// Host: fixed port for the network listener (development).
    public var port: UInt16?
    /// Display: connect straight to "host:port", skipping Bonjour (development; loopback needs no Local Network permission).
    public var directConnect: String?
    /// Display: keep every network path even when the host is this Mac (development, to exercise multi-path).
    public var allPaths = false
    /// Opens a window at launch for UI review: "popover", "settings", "roles", "permission" (development).
    public var preview: String?
    /// Display: write received sound to this WAV file at real-time pace instead of playing it (automated tests).
    public var audioDumpPath: String?
    /// Host: capture (and mute) only this process instead of all system sound (development builds, for tests that
    /// must not silence the rest of the Mac).
    public var audioTapProcess: Int32?

    public static let current = LaunchOptions(arguments: CommandLine.arguments)

    public init(arguments: [String]) {
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--profile": profile = iterator.next()
            case "--role": role = iterator.next()
            case "--windowed": windowed = true
            case "--local-tcp": localTCP = true
            case "--test-pattern": testPattern = true
            case "--dump-frames": frameDumpDirectory = iterator.next()
            case "--verbose": verbose = true
            case "--port": port = iterator.next().flatMap(UInt16.init)
            case "--connect": directConnect = iterator.next()
            case "--preview": preview = iterator.next()
            case "--all-paths": allPaths = true
            case "--audio-dump": audioDumpPath = iterator.next()
            case "--audio-tap-pid":
                let value = iterator.next().flatMap(Int32.init)
                #if DEBUG
                audioTapProcess = value
                #else
                _ = value
                #endif
            case "--auto-accept":
                #if DEBUG
                autoAccept = true
                #endif
            default: break
            }
        }
    }
}
