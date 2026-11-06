import Foundation
import SystemConfiguration

public enum DeviceInfo {
    /// The user-visible computer name, e.g. "Kams's MacBook Pro".
    public static var computerName: String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        return Host.current().localizedName ?? "Mac"
    }

    /// Hardware model identifier, e.g. "Mac15,9" or "MacBookPro15,1".
    public static var modelIdentifier: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    public static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// "arm64", "x86_64" or "x86_64 (Rosetta)".
    public static var runningArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let underRosetta = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        return underRosetta ? "x86_64 (Rosetta)" : "x86_64"
        #endif
    }

    public static var isAppleSilicon: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }
}

public enum MonotonicClock {
    /// Nanoseconds on a monotonic clock that is comparable across processes on the same machine.
    @inline(__always)
    public static func nanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    @inline(__always)
    public static func seconds() -> Double {
        Double(nanoseconds()) / 1_000_000_000
    }
}
