#if os(Linux)
import Foundation

/// The Linux counterpart of the macOS memory-pressure level, derived from pressure stall information (PSI).
///
/// - warn: some task waited on memory for at least 10% of the last 10 s (one second in ten). Reclaim, swap-in or
///   refault stalls at that rate are slowdowns a person at the machine notices, which is where macOS raises warn.
/// - critical: every non-idle task stalled on memory for at least 10% of the last 10 s (`full`). The whole machine
///   is thrashing, the closest Linux state to macOS's critical level just before jetsam starts killing.
///
/// avg10 matches the recorder's 10 s tick, so each tick judges the interval it covers. Kernels without PSI (built
/// without it, or booted with psi=0) fall back to available memory: under 10% of RAM is warn, under 5% critical.
public enum LinuxPressure {
    public static let memorySomeWarn = 10.0
    public static let memoryFullCritical = 10.0
    public static let availableWarnFraction = 0.10
    public static let availableCriticalFraction = 0.05

    /// CPU has no system-wide `full` stall, so both levels come from `some`: the share of time at least one runnable
    /// task waited for a CPU. Plenty of waiting is normal on a busy build machine, so warn starts at 40%; at 80%
    /// tasks queue almost all the time and the CPU is saturated.
    public static let cpuSomeWarn = 40.0
    public static let cpuSomeCritical = 80.0

    static func memoryLevel(psi: LinuxProc.PSI?, available: UInt64, total: UInt64) -> PressureLevel {
        guard let psi else {
            guard total > 0 else { return .normal }
            let fraction = Double(available) / Double(total)
            if fraction < availableCriticalFraction { return .critical }
            return fraction < availableWarnFraction ? .warn : .normal
        }
        if let full = psi.fullAvg10, full >= memoryFullCritical { return .critical }
        return psi.someAvg10 >= memorySomeWarn ? .warn : .normal
    }

    static func cpuLevel(psi: LinuxProc.PSI?) -> PressureLevel {
        guard let psi else { return .normal }
        if psi.someAvg10 >= cpuSomeCritical { return .critical }
        return psi.someAvg10 >= cpuSomeWarn ? .warn : .normal
    }
}

/// Counters from /proc/vmstat that become per-interval deltas.
struct LinuxVMCounters: Sendable, Equatable {
    var swapins: UInt64
    var swapouts: UInt64
    var majorFaults: UInt64
    var reclaimWrites: UInt64

    init(swapins: UInt64, swapouts: UInt64, majorFaults: UInt64, reclaimWrites: UInt64) {
        self.swapins = swapins
        self.swapouts = swapouts
        self.majorFaults = majorFaults
        self.reclaimWrites = reclaimWrites
    }

    static let names = ["pswpin", "pswpout", "pgmajfault", "nr_vmscan_write"]

    init(vmstat: [String: UInt64]) {
        self.init(
            swapins: vmstat["pswpin"] ?? 0, swapouts: vmstat["pswpout"] ?? 0, majorFaults: vmstat["pgmajfault"] ?? 0,
            reclaimWrites: vmstat["nr_vmscan_write"] ?? 0)
    }
}

public struct MemorySampler {
    private var previous: LinuxVMCounters?
    private let procRoot: String

    public init() {
        self.init(procRoot: "/proc")
    }

    init(procRoot: String) {
        self.procRoot = procRoot
    }

    /// Nil when meminfo can't be read or lacks a required field, so a failure never looks like real zero usage.
    public mutating func sample() -> MemoryReading? {
        let meminfo = LinuxProc.readString(procRoot + "/meminfo").map(LinuxProc.meminfo)
        let vmstat = LinuxProc.readString(procRoot + "/vmstat").map {
            LinuxVMCounters(vmstat: LinuxProc.counters($0, names: LinuxVMCounters.names))
        }
        let psi = LinuxProc.readString(procRoot + "/pressure/memory").flatMap(LinuxProc.psi)
        return record(meminfo: meminfo, vmstat: vmstat, psi: psi)
    }

    // A failed read clears `previous` so the next good sample reports zero deltas instead of a spike.
    mutating func record(meminfo: [String: UInt64]?, vmstat: LinuxVMCounters?, psi: LinuxProc.PSI?) -> MemoryReading? {
        guard let meminfo, let vmstat,
            let reading = Self.reading(meminfo: meminfo, previous: previous, current: vmstat, psi: psi)
        else {
            previous = nil
            return nil
        }
        previous = vmstat
        return reading
    }

    /// Used is what the kernel can't hand out without reclaiming (total − MemAvailable), as `free` reports it.
    /// Wired is kernel memory that can't be reclaimed, compressed is the zswap pool, and app is the rest of used,
    /// so used = app + wired + compressed as on macOS.
    static func reading(
        meminfo m: [String: UInt64], previous: LinuxVMCounters?, current: LinuxVMCounters, psi: LinuxProc.PSI?
    ) -> MemoryReading? {
        guard let total = m["MemTotal"], total > 0, let available = m["MemAvailable"], let free = m["MemFree"],
            let swapTotal = m["SwapTotal"], let swapFree = m["SwapFree"]
        else { return nil }
        let used = total > available ? total - available : 0
        let kernel = (m["SUnreclaim"] ?? 0) &+ (m["KernelStack"] ?? 0) &+ (m["PageTables"] ?? 0)
            &+ (m["SecPageTables"] ?? 0)
        let wired = min(kernel, used)
        let compressed = min(m["Zswap"] ?? 0, used - wired)
        func delta(_ keyPath: KeyPath<LinuxVMCounters, UInt64>) -> UInt64 {
            guard let previous else { return 0 }
            return counterDelta(previous[keyPath: keyPath], current[keyPath: keyPath])
        }
        return MemoryReading(
            total: total,
            used: used,
            app: used - wired - compressed,
            wired: wired,
            compressed: compressed,
            free: free,
            fileBacked: (m["Active(file)"] ?? 0) &+ (m["Inactive(file)"] ?? 0),
            pressure: LinuxPressure.memoryLevel(psi: psi, available: available, total: total),
            memorystatusLevel: Int(min(available, total) * 100 / total),
            swapUsed: swapTotal > swapFree ? swapTotal - swapFree : 0,
            swapTotal: swapTotal,
            swapins: delta(\.swapins),
            swapouts: delta(\.swapouts),
            pageins: delta(\.majorFaults),
            pageouts: delta(\.reclaimWrites))
    }
}
#endif
