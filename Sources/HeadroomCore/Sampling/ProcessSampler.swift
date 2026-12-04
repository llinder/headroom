#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

public struct ProcessKey: Hashable, Sendable {
    public var pid: Int32
    /// Microseconds since the epoch; with the pid it survives pid reuse.
    public var start: UInt64

    public init(pid: Int32, start: UInt64) {
        self.pid = pid
        self.start = start
    }
}

public struct ProcessIdentity: Sendable, Equatable {
    public var key: ProcessKey
    public var ppid: Int32
    public var uid: UInt32
    public var name: String
    public var path: String
    #if os(Linux)
    /// Runs inside a container's cgroup (Docker, Kind, Podman, LXC). macOS runs containers inside a VM, whose one
    /// process the name rules catch, so it has no counterpart there.
    public var containerized = false
    #endif

    public init(key: ProcessKey, ppid: Int32, uid: UInt32, name: String, path: String) {
        self.key = key
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.path = path
    }
}

public struct ProcessUsage: Sendable, Equatable {
    public var identity: ProcessIdentity
    public var cpuSeconds: Double
    public var footprint: UInt64
    public var diskReadBytes: UInt64
    public var diskWriteBytes: UInt64
    /// False when the kernel refused rusage (EPERM); usage fields are then zero.
    public var attributed: Bool

    public init(
        identity: ProcessIdentity, cpuSeconds: Double, footprint: UInt64, diskReadBytes: UInt64,
        diskWriteBytes: UInt64, attributed: Bool
    ) {
        self.identity = identity
        self.cpuSeconds = cpuSeconds
        self.footprint = footprint
        self.diskReadBytes = diskReadBytes
        self.diskWriteBytes = diskWriteBytes
        self.attributed = attributed
    }
}

public struct ProcessSampler {
    struct Totals: Equatable {
        var cpu: Double
        var diskRead: UInt64
        var diskWrite: UInt64
        #if os(Linux)
        /// False when `io` couldn't be read, so the disk totals are no baseline: the next readable `io` holds the
        /// process's whole lifetime of I/O, not one interval's.
        var hasIO = true
        #endif
    }

    #if os(macOS)
    private let timebase: mach_timebase_info_data_t
    private var pids = [Int32](repeating: 0, count: 1024)
    // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN) isn't imported into Swift.
    private var pathBuffer = [UInt8](repeating: 0, count: 4096)
    private var nameBuffer = [UInt8](repeating: 0, count: 256)
    #elseif os(Linux)
    private let procRoot: String
    private let ticksPerSecond: UInt64
    private let ioOwner: UInt32?
    private let bootAnchor: URL?
    /// Kernel threads seen on the last sweep. A host has a few hundred, almost all permanent, and reading each
    /// one's `stat` only to skip it was about a fifth of a pass. A pid leaves the set when it is missing from a
    /// sweep. If a kernel thread exits and its pid is reused before the next sweep, the new process is skipped as a
    /// kernel thread for its whole life and its CPU goes to the system remainder. That needs the pid space to wrap
    /// within a sweep interval: unlikely at the 4194304 that systemd 243 and later set as `pid_max`, possible under
    /// a fork-heavy build at the kernel's own default, 32768 on a host with 32 CPUs or fewer.
    private var kernelThreads: Set<Int32> = []
    #endif
    private var previous: [ProcessKey: Totals] = [:]
    private var identities: [ProcessKey: ProcessIdentity] = [:]
    private var previousSweep: UInt64?

    #if os(macOS)
    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = info
    }

    /// The `Ns` parameter names are historical: the inputs are Mach absolute ticks, scaled by the timebase.
    public static func cpuSeconds(userNs: UInt64, systemNs: UInt64, timebase: mach_timebase_info_data_t) -> Double {
        guard timebase.denom != 0 else { return 0 }
        let ticks = Double(userNs) + Double(systemNs)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
    #endif

    /// A key with no baseline that started at or after the previous sweep was born this interval, so its whole
    /// lifetime total belongs to it. Any other unseen key (the first sweep, or one after a discard) already
    /// existed, and its lifetime total would be misread as this interval's work.
    static func bornSince(_ key: ProcessKey, previousSweep: UInt64?) -> Bool {
        guard let previousSweep else { return false }
        return key.start >= previousSweep
    }

    static func delta(previous: [ProcessKey: Totals], key: ProcessKey, total: Double, previousSweep: UInt64?) -> Double {
        guard let prior = previous[key] else { return bornSince(key, previousSweep: previousSweep) ? total : 0 }
        return total >= prior.cpu ? total - prior.cpu : 0
    }

    static func writeDelta(prior: Totals?, key: ProcessKey, total: UInt64, previousSweep: UInt64?) -> UInt64 {
        guard let prior else { return bornSince(key, previousSweep: previousSweep) ? total : 0 }
        return counterDelta(prior.diskWrite, total)
    }

    /// Wall-clock microseconds since the epoch, the same clock as `ProcessKey.start`.
    private static func wallMicros() -> UInt64 {
        var now = timeval()
        gettimeofday(&now, nil)
        return UInt64(now.tv_sec) &* 1_000_000 &+ UInt64(now.tv_usec)
    }

    #if os(macOS)
    public mutating func sweep() -> [ProcessUsage] {
        // Taken before the pid list, so a process born while this sweep runs but missed by it still counts as
        // born after this sweep on the next one.
        let sweepTime = Self.wallMicros()
        let count = listPids()
        var usages: [ProcessUsage] = []
        usages.reserveCapacity(count)
        var nextPrevious: [ProcessKey: Totals] = [:]
        nextPrevious.reserveCapacity(count)
        var nextIdentities: [ProcessKey: ProcessIdentity] = [:]
        nextIdentities.reserveCapacity(count)

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 0, let bsd = Self.bsdInfo(pid) else { continue }
            let key = Self.key(pid: pid, bsd: bsd)
            // PROC_PIDTBSDINFO is needed every sweep to build the key, so the cache only spares the path and
            // name lookups; that still avoids two syscalls per process per sweep.
            let identity = identities[key] ?? makeIdentity(key: key, bsd: bsd)
            nextIdentities[key] = identity

            let rusage: rusage_info_v6
            switch readRusage(pid) {
            case .gone:
                nextIdentities[key] = nil
                continue
            case .denied:
                usages.append(
                    ProcessUsage(
                        identity: identity, cpuSeconds: 0, footprint: 0, diskReadBytes: 0, diskWriteBytes: 0,
                        attributed: false))
                continue
            case .ok(let info):
                rusage = info
            }
            let total = Self.cpuSeconds(
                userNs: rusage.ri_user_time, systemNs: rusage.ri_system_time, timebase: timebase)
            let prior = previous[key]
            usages.append(
                ProcessUsage(
                    identity: identity,
                    cpuSeconds: Self.delta(previous: previous, key: key, total: total, previousSweep: previousSweep),
                    footprint: rusage.ri_phys_footprint,
                    diskReadBytes: prior.map { counterDelta($0.diskRead, rusage.ri_diskio_bytesread) } ?? 0,
                    diskWriteBytes: Self.writeDelta(
                        prior: prior, key: key, total: rusage.ri_diskio_byteswritten, previousSweep: previousSweep),
                    attributed: true))
            nextPrevious[key] = Totals(
                cpu: total, diskRead: rusage.ri_diskio_bytesread, diskWrite: rusage.ri_diskio_byteswritten)
        }
        previous = nextPrevious
        identities = nextIdentities
        previousSweep = sweepTime
        return usages
    }

    /// Returns the number of valid entries in `pids`, growing the buffer until the list fits.
    private mutating func listPids() -> Int {
        while true {
            let bytes = Int32(pids.count * MemoryLayout<Int32>.stride)
            let count = Int(pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, bytes) })
            guard count > 0 else { return 0 }
            // A full buffer may have truncated the list.
            if count < pids.count { return count }
            pids = [Int32](repeating: 0, count: pids.count * 2)
        }
    }

    /// Nil when the process exited mid-sweep or can't be inspected (ESRCH, EPERM); either way it can't be keyed.
    private static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return written == size ? info : nil
    }

    private static func key(pid: Int32, bsd: proc_bsdinfo) -> ProcessKey {
        ProcessKey(pid: pid, start: bsd.pbi_start_tvsec &* 1_000_000 &+ bsd.pbi_start_tvusec)
    }

    private mutating func makeIdentity(key: ProcessKey, bsd: proc_bsdinfo) -> ProcessIdentity {
        Self.makeIdentity(key: key, bsd: bsd, pathBuffer: &pathBuffer, nameBuffer: &nameBuffer)
    }

    private static func makeIdentity(
        key: ProcessKey, bsd: proc_bsdinfo, pathBuffer: inout [UInt8], nameBuffer: inout [UInt8]
    ) -> ProcessIdentity {
        let pathLength = proc_pidpath(key.pid, &pathBuffer, UInt32(pathBuffer.count))
        let path = pathLength > 0 ? String(decoding: pathBuffer[..<Int(pathLength)], as: UTF8.self) : ""
        let nameLength = proc_name(key.pid, &nameBuffer, UInt32(nameBuffer.count))
        var name = nameLength > 0 ? String(decoding: nameBuffer[..<Int(nameLength)], as: UTF8.self) : ""
        if name.isEmpty { name = (path as NSString).lastPathComponent }
        if name.isEmpty { name = "pid \(key.pid)" }
        return ProcessIdentity(key: key, ppid: Int32(bitPattern: bsd.pbi_ppid), uid: bsd.pbi_uid, name: name, path: path)
    }

    /// One-off lookup for short-lived callers such as hooks; nil when the process is gone or off limits.
    public static func identity(pid: Int32) -> ProcessIdentity? {
        guard pid > 0, let bsd = bsdInfo(pid) else { return nil }
        var pathBuffer = [UInt8](repeating: 0, count: 4096)
        var nameBuffer = [UInt8](repeating: 0, count: 256)
        return makeIdentity(key: key(pid: pid, bsd: bsd), bsd: bsd, pathBuffer: &pathBuffer, nameBuffer: &nameBuffer)
    }

    private enum RusageResult {
        case ok(rusage_info_v6)
        /// EPERM: the process is real but off limits, so it is reported unattributed.
        case denied
        /// ESRCH or any other failure: treated as exited mid-sweep.
        case gone
    }

    private func readRusage(_ pid: Int32) -> RusageResult {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        if status == 0 { return .ok(info) }
        return errno == EPERM ? .denied : .gone
    }
    #endif

    func isTracked(_ key: ProcessKey) -> Bool {
        identities[key] != nil
    }
}

#if os(Linux)
extension ProcessSampler {
    public init() {
        self.init(
            procRoot: "/proc", ticksPerSecond: UInt64(max(sysconf(Int32(_SC_CLK_TCK)), 1)),
            ioOwner: geteuid() == 0 ? nil : getuid(), bootAnchor: BootAnchor.defaultURL())
    }

    /// `procRoot` points tests at a recorded /proc tree. `ioOwner` is the one uid whose processes' io files are
    /// readable, so the others' aren't tried; nil (root, or a recorded tree) tries every process. `bootAnchor` is
    /// where the boot time the keys are built on is kept (see `BootAnchor`).
    init(procRoot: String, ticksPerSecond: UInt64, ioOwner: UInt32? = nil, bootAnchor: URL? = nil) {
        self.procRoot = procRoot
        self.ticksPerSecond = ticksPerSecond
        self.ioOwner = ioOwner
        self.bootAnchor = bootAnchor
    }

    /// Start time in microseconds since the epoch, the same clock as macOS's `pbi_start_tvsec`. The kernel keeps
    /// it as clock ticks since boot; adding /proc/stat's btime gives every reader the same key for a process.
    static func startMicros(bootTime: UInt64, starttime: UInt64, ticksPerSecond: UInt64) -> UInt64 {
        bootTime &* 1_000_000 &+ starttime &* 1_000_000 / ticksPerSecond
    }

    /// CPU and memory are readable for every process; disk I/O only for the caller's own, so other users'
    /// processes report no disk writes but stay attributed. Kernel threads are left to the `.system` remainder.
    public mutating func sweep() -> [ProcessUsage] {
        // Taken before the pid list, so a process born while this sweep runs but missed by it still counts as
        // born after this sweep on the next one. It is in the keys' frame (btime plus ticks since boot), not the
        // wall clock: btime is whole seconds, and a wall-clock sweep time would make a process born up to a second
        // after the sweep look older than it.
        let sweepTicks = Self.bootClockTicks(ticksPerSecond: ticksPerSecond)
        // Read every sweep, so the keys agree with the hooks' reads; the anchor holds it still across clock steps.
        guard let bootTime = BootAnchor.bootTime(procRoot: procRoot, anchor: bootAnchor) else { return [] }
        let sweepTime = Self.startMicros(bootTime: bootTime, starttime: sweepTicks, ticksPerSecond: ticksPerSecond)
        let pids = Self.listPids(procRoot: procRoot)
        var usages: [ProcessUsage] = []
        usages.reserveCapacity(pids.count)
        var nextPrevious: [ProcessKey: Totals] = [:]
        nextPrevious.reserveCapacity(pids.count)
        var nextIdentities: [ProcessKey: ProcessIdentity] = [:]
        nextIdentities.reserveCapacity(pids.count)
        var nextKernelThreads: Set<Int32> = []
        nextKernelThreads.reserveCapacity(kernelThreads.count)

        for pid in pids {
            if kernelThreads.contains(pid) {
                nextKernelThreads.insert(pid)
                continue
            }
            let dir = "\(procRoot)/\(pid)"
            // A missing stat or status means the process exited mid-sweep.
            guard let stat = LinuxProc.readString(dir + "/stat", singleOpen: true).flatMap({ LinuxProc.pidStat($0) })
            else { continue }
            if stat.isKernelThread {
                nextKernelThreads.insert(pid)
                continue
            }
            guard let status = LinuxProc.readString(dir + "/status", singleOpen: true).flatMap({ LinuxProc.pidStatus($0) })
            else { continue }
            let key = ProcessKey(
                pid: pid, start: Self.startMicros(bootTime: bootTime, starttime: stat.starttime, ticksPerSecond: ticksPerSecond))
            let identity = identities[key] ?? Self.makeIdentity(dir: dir, key: key, stat: stat, uid: status.uid)
            nextIdentities[key] = identity

            let total = Double(stat.utime &+ stat.stime) / Double(ticksPerSecond)
            let io = ioOwner == nil || ioOwner == status.uid
                ? LinuxProc.readString(dir + "/io", singleOpen: true).flatMap { LinuxProc.pidIO($0) } : nil
            let prior = previous[key]
            usages.append(
                ProcessUsage(
                    identity: identity,
                    cpuSeconds: Self.delta(previous: previous, key: key, total: total, previousSweep: previousSweep),
                    footprint: status.footprint,
                    diskReadBytes: io.flatMap { io in
                        prior.flatMap { $0.hasIO ? counterDelta($0.diskRead, io.read) : nil }
                    } ?? 0,
                    diskWriteBytes: io.map {
                        prior?.hasIO == false
                            ? 0 : Self.writeDelta(prior: prior, key: key, total: $0.write, previousSweep: previousSweep)
                    } ?? 0,
                    attributed: true))
            nextPrevious[key] = Totals(cpu: total, diskRead: io?.read ?? 0, diskWrite: io?.write ?? 0, hasIO: io != nil)
        }
        previous = nextPrevious
        identities = nextIdentities
        kernelThreads = nextKernelThreads
        previousSweep = sweepTime
        return usages
    }

    /// CLOCK_BOOTTIME in whole clock ticks, the clock and resolution of a process's `starttime`.
    static func bootClockTicks(ticksPerSecond: UInt64) -> UInt64 {
        var now = timespec()
        clock_gettime(CLOCK_BOOTTIME, &now)
        return UInt64(now.tv_sec) &* ticksPerSecond &+ UInt64(now.tv_nsec) &* ticksPerSecond / 1_000_000_000
    }

    static func listPids(procRoot: String) -> [Int32] {
        guard let dir = opendir(procRoot) else { return [] }
        defer { closedir(dir) }
        var pids: [Int32] = []
        while let entry = readdir(dir) {
            // Digits straight from d_name: /proc has an entry per process and this runs every sweep.
            let pid = withUnsafeBytes(of: &entry.pointee.d_name) { raw -> Int32? in
                var value: Int32 = 0
                for (i, byte) in raw.enumerated() {
                    if byte == 0 { return i > 0 ? value : nil }
                    guard byte >= 0x30, byte <= 0x39, i < 9 else { return nil }
                    value = value * 10 + Int32(byte - 0x30)
                }
                return nil
            }
            if let pid, pid > 0 { pids.append(pid) }
        }
        return pids
    }

    /// The path is the executable's (`exe`), which only the owner (or root) may read; otherwise argv[0] when it is
    /// absolute. `comm` is cut at 15 bytes, so a longer argv[0] basename that starts with it is the better name.
    static func makeIdentity(dir: String, key: ProcessKey, stat: LinuxProc.PidStat, uid: UInt32) -> ProcessIdentity {
        let argv0 = LinuxProc.read(dir + "/cmdline").flatMap { LinuxProc.cmdline($0).first } ?? ""
        var path = readLink(dir + "/exe") ?? ""
        if path.hasSuffix(" (deleted)") { path.removeLast(" (deleted)".count) }
        if path.isEmpty, argv0.hasPrefix("/") { path = argv0 }
        var name = stat.comm
        let argvName = argv0.split(separator: "/").last.map(String.init) ?? ""
        if name.utf8.count >= 15, argvName.count > name.count, argvName.hasPrefix(name) { name = argvName }
        if name.isEmpty { name = (path as NSString).lastPathComponent }
        if name.isEmpty { name = "pid \(key.pid)" }
        var identity = ProcessIdentity(key: key, ppid: stat.ppid, uid: uid, name: name, path: path)
        identity.containerized = LinuxProc.readString(dir + "/cgroup", singleOpen: true).map(LinuxProc.isContainerCgroup) ?? false
        return identity
    }

    private static func readLink(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = readlink(path, &buffer, buffer.count)
        guard length > 0 else { return nil }
        return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// One-off lookup for short-lived callers such as hooks; nil when the process is gone or off limits.
    public static func identity(pid: Int32) -> ProcessIdentity? {
        identity(pid: pid, procRoot: "/proc", bootTime: hookBootTime, ticksPerSecond: UInt64(max(sysconf(Int32(_SC_CLK_TCK)), 1)))
    }

    /// This process's total CPU seconds and footprint, for the recorder's own cost.
    public static func selfUsage() -> (cpu: Double, footprint: UInt64)? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF.rawValue, &usage) == 0,
            let status = LinuxProc.readString("/proc/self/status", singleOpen: true).flatMap({ LinuxProc.pidStatus($0) })
        else { return nil }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return (seconds(usage.ru_utime) + seconds(usage.ru_stime), status.footprint)
    }

    // Read once per process: a hook walks up to 64 ancestors and every one needs it.
    private static let hookBootTime = BootAnchor.hookBootTime(
        procRoot: "/proc", environment: ProcessInfo.processInfo.environment)

    static func identity(pid: Int32, procRoot: String, bootTime: UInt64?, ticksPerSecond: UInt64) -> ProcessIdentity? {
        let dir = "\(procRoot)/\(pid)"
        guard pid > 0, let bootTime, let stat = LinuxProc.readString(dir + "/stat", singleOpen: true).flatMap({ LinuxProc.pidStat($0) }),
            let status = LinuxProc.readString(dir + "/status", singleOpen: true).flatMap({ LinuxProc.pidStatus($0) })
        else { return nil }
        let key = ProcessKey(
            pid: pid, start: startMicros(bootTime: bootTime, starttime: stat.starttime, ticksPerSecond: ticksPerSecond))
        return makeIdentity(dir: dir, key: key, stat: stat, uid: status.uid)
    }
}
#endif
