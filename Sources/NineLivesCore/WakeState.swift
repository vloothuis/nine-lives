import Foundation
import IOKit

/// A maintenance wake can have CPU and networking for a few seconds. Check the
/// power domain, not the lid or display (a docked or locked Mac can be fully awake).
struct WakeState {
    var capabilities: UInt32?
    var lastWake: Date?
    var sleeping: Bool

    static func current(sleeping: Bool) -> Self {
        Self(capabilities: systemCapabilities(), lastWake: wakeTime(), sleeping: sleeping)
    }

    private static func systemCapabilities() -> UInt32? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? NSNumber)?.uint32Value
    }

    private static func wakeTime() -> Date? {
        var time = timeval()
        var size = MemoryLayout.size(ofValue: time)
        guard sysctlbyname("kern.waketime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000)
    }

    var fullyAwake: Bool {
        // XNU kIOPMSystemCapabilityGraphics. If the registry key is absent,
        // fall back to NSWorkspace sleep and wake notifications.
        !sleeping && (capabilities.map { $0 & 0x02 != 0 } ?? true)
    }

    func ready(at now: Date) -> Bool {
        guard fullyAwake else { return false }
        guard let lastWake, lastWake <= now else { return true }
        return now.timeIntervalSince(lastWake) >= 10
    }

    /// SSH can take several minutes to report a broken connection. A later
    /// failure while awake, or one on a fresh connection, still counts.
    func interruptedBySleep(start: Date, end: Date) -> Bool {
        if !fullyAwake { return true }
        guard let lastWake, start < lastWake, lastWake <= end else { return false }
        return end.timeIntervalSince(lastWake) <= 180
    }
}

extension SuspendingClock.Instant {
    /// This clock pauses during system sleep, unlike the wall dates shown in Activity.
    func seconds(until end: Self = .now) -> TimeInterval {
        let parts = duration(to: end).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
