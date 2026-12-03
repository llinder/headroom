#if os(Linux)
import Foundation
import Glibc

/// Reads and parses the Linux /proc and /sys files the samplers use. Every parser takes the file's contents, so
/// tests run them against recorded fixtures instead of the live kernel.
enum LinuxProc {
    /// The whole file, or nil when it can't be opened or read. /proc files report a size of 0, so the buffer grows
    /// as it fills and the file is read until `read` returns 0. A short read is not the end: a multi-record
    /// seq_file such as `/proc/diskstats`, `/proc/vmstat` or `/proc/self/maps` hands out at most a page per read
    /// and stops at a record boundary, so its first read comes back short with more to follow.
    ///
    /// `singleOpen` is for the per-pid files the sweep reads thousands of times (`stat`, `status`, `io`,
    /// `cgroup`). The kernel builds each of those whole with `single_open` and hands out as much as fits, so a
    /// short read is their end, and stopping there saves the empty read at EOF. A regular file also reads short
    /// only at its end.
    static func read(_ path: String, singleOpen: Bool = false) -> [UInt8]? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 4096)
        var filled = 0
        while true {
            if filled == bytes.count { bytes += repeatElement(0, count: bytes.count) }
            let n = bytes.withUnsafeMutableBytes { Glibc.read(fd, $0.baseAddress! + filled, $0.count - filled) }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            filled += n
            if n == 0 || (singleOpen && filled < bytes.count) {
                bytes.removeSubrange(filled...)
                return bytes
            }
        }
    }

    static func readString(_ path: String, singleOpen: Bool = false) -> String? {
        read(path, singleOpen: singleOpen).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: /proc/stat

    /// Per-core ticks from the `cpuN` lines. Steal, irq and softirq count as system time and iowait as idle, so a
    /// core is busy whenever it ran something, or the hypervisor took it away. Guest time is already in user.
    static func coreTicks(stat: String) -> [CoreTicks]? {
        let text = Bytes(stat)
        var cores: [CoreTicks] = []
        var malformed = false
        // The cpu lines come first; stopping after them skips the long interrupt counts.
        text.forEachLine { line in
            guard text.hasPrefix("cpu", line) else { return false }
            let fields = text.fields(line, limit: 9)
            // The aggregate `cpu` line has no digit after the prefix.
            guard fields[0].count > 3 else { return true }
            guard fields.count >= 5 else {
                malformed = true
                return false
            }
            // user nice system idle iowait irq softirq steal
            func at(_ i: Int) -> UInt64 { i + 1 < fields.count ? text.uint(fields[i + 1]) ?? 0 : 0 }
            cores.append(
                CoreTicks(user: at(0), system: at(2) &+ at(5) &+ at(6) &+ at(7), idle: at(3) &+ at(4), nice: at(1)))
            return true
        }
        return malformed || cores.isEmpty ? nil : cores
    }

    /// Boot time in seconds since the epoch. The kernel derives it from one stored offset, so every process that
    /// reads it gets the same value until the wall clock is stepped.
    static func bootTime(stat: String) -> UInt64? {
        let text = Bytes(stat)
        var bootTime: UInt64?
        text.forEachLine { line in
            guard text.hasPrefix("btime ", line) else { return true }
            bootTime = text.fields(line).dropFirst().first.flatMap(text.uint)
            return false
        }
        return bootTime
    }

    // MARK: /proc/meminfo and /proc/vmstat

    /// Values in bytes: meminfo reports kB, except for the `HugePages_*` counts, which are skipped.
    static func meminfo(_ meminfo: String) -> [String: UInt64] {
        let text = Bytes(meminfo)
        var values: [String: UInt64] = [:]
        text.forEachLine { line in
            guard let colon = text.firstIndex(of: UInt8(ascii: ":"), in: line) else { return true }
            let rest = text.fields(colon + 1..<line.upperBound)
            guard rest.count == 2, let number = text.uint(rest[0]), text.equals("kB", rest[1]) else { return true }
            values[text.string(line.lowerBound..<colon)] = number &* 1024
            return true
        }
        return values
    }

    /// The named counters of a `name value` file such as /proc/vmstat; the file has a few hundred, the samplers need
    /// a handful.
    static func counters(_ counters: String, names: [String]) -> [String: UInt64] {
        let text = Bytes(counters)
        let wanted = names.map { Array($0.utf8) }
        var values: [String: UInt64] = [:]
        text.forEachLine { line in
            // Matched on bytes before anything is split: almost every line is one the caller doesn't want.
            var match: Int?
            var n = 0
            while n < wanted.count, match == nil {
                if text.isWord(wanted[n], at: line) { match = n }
                n += 1
            }
            guard let match else { return true }
            let fields = text.fields(line, limit: 3)
            guard fields.count == 2, let value = text.uint(fields[1]) else { return true }
            values[names[match]] = value
            return values.count < names.count
        }
        return values
    }

    // MARK: /proc/pressure

    /// Pressure stall information: the share of the last 10 and 60 seconds in which some (or all non-idle) tasks
    /// waited on a resource, in percent. System-wide CPU pressure has no meaningful `full` line, so it may be absent.
    struct PSI: Sendable, Equatable {
        var someAvg10: Double
        var someAvg60: Double
        var fullAvg10: Double?
        var fullAvg60: Double?
    }

    static func psi(_ psi: String) -> PSI? {
        let text = Bytes(psi)
        var some: (Double, Double)?
        var full: (Double, Double)?
        text.forEachLine { line in
            let fields = text.fields(line)
            guard let kind = fields.first else { return true }
            var avg10: Double?
            var avg60: Double?
            for field in fields.dropFirst() {
                if text.hasPrefix("avg10=", field) { avg10 = Double(text.string(field.lowerBound + 6..<field.upperBound)) }
                if text.hasPrefix("avg60=", field) { avg60 = Double(text.string(field.lowerBound + 6..<field.upperBound)) }
            }
            guard let avg10, let avg60 else { return true }
            if text.equals("some", kind) { some = (avg10, avg60) }
            if text.equals("full", kind) { full = (avg10, avg60) }
            return true
        }
        guard let some else { return nil }
        return PSI(someAvg10: some.0, someAvg60: some.1, fullAvg10: full?.0, fullAvg60: full?.1)
    }

    // MARK: /proc/<pid>

    struct PidStat: Sendable, Equatable {
        var comm: String
        var ppid: Int32
        var flags: UInt64
        /// Clock ticks (USER_HZ).
        var utime: UInt64
        var stime: UInt64
        /// Clock ticks since boot.
        var starttime: UInt64

        /// PF_KTHREAD: kernel threads have no user memory, and their CPU belongs to the system.
        var isKernelThread: Bool { flags & 0x0020_0000 != 0 }
    }

    /// `comm` sits in parentheses and may itself contain spaces and parentheses, so the fields after it are found
    /// from the last `)`.
    static func pidStat(_ stat: String) -> PidStat? {
        let text = Bytes(stat)
        guard let open = text.firstIndex(of: UInt8(ascii: "("), in: 0..<text.count),
            let close = text.lastIndex(of: UInt8(ascii: ")")), open < close
        else { return nil }
        // Fields after comm start at field 3 (state); field n is at position n - 3. ppid, flags, utime, stime and
        // starttime are fields 4, 9, 14, 15 and 22.
        let numbers = text.numbers(from: close + 1, at: [1, 6, 11, 12, 19])
        guard let ppid = numbers[0].flatMap({ Int32(exactly: $0) }), let flags = numbers[1], let utime = numbers[2],
            let stime = numbers[3], let starttime = numbers[4]
        else { return nil }
        return PidStat(
            comm: text.string(open + 1..<close), ppid: ppid, flags: flags, utime: utime, stime: stime,
            starttime: starttime)
    }

    struct PidStatus: Sendable, Equatable {
        var uid: UInt32
        /// Anonymous resident memory plus what is swapped out: the closest match to macOS's physical footprint,
        /// which counts a process's private memory wherever it currently lives and leaves out shared file pages.
        var footprint: UInt64
    }

    static func pidStatus(_ status: String) -> PidStatus? {
        let text = Bytes(status)
        // Real, effective, saved and filesystem uid; the real uid is the owner, as on macOS. Kernel threads and
        // zombies have no memory lines, which reads as no footprint.
        guard let uid = text.number(afterLineStarting: "Uid:").flatMap({ UInt32(exactly: $0) }) else { return nil }
        let anon = text.number(afterLineStarting: "RssAnon:") ?? 0
        let swap = text.number(afterLineStarting: "VmSwap:") ?? 0
        return PidStatus(uid: uid, footprint: (anon &+ swap) &* 1024)
    }

    /// Bytes the process caused to be read from and written to storage. The file is readable only for the
    /// caller's own processes (and with ptrace rights), so other users' processes have no disk attribution.
    static func pidIO(_ io: String) -> (read: UInt64, write: UInt64)? {
        let text = Bytes(io)
        guard let read = text.number(afterLineStarting: "read_bytes:"),
            let write = text.number(afterLineStarting: "write_bytes:")
        else { return nil }
        return (read, write)
    }

    /// argv, split on NUL. Empty for kernel threads and zombies.
    static func cmdline(_ bytes: [UInt8]) -> [String] {
        bytes.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }

    private static let containerCgroupMarkers = ["/docker-", "/docker/", "kubepods", "/libpod-", "/lxc.payload.", "/buildkit/"]

    /// True for a process inside a Docker, Kind (kubelet), Podman or LXC container. Each of those runs its
    /// processes in a cgroup named after the container; the engines themselves (`docker.service`,
    /// `containerd.service`) don't match.
    static func isContainerCgroup(_ text: String) -> Bool {
        text.split(separator: "\n").contains { line in
            // `hierarchy:controllers:path`; only the path counts.
            guard let path = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).last else {
                return false
            }
            return containerCgroupMarkers.contains { path.contains($0) }
        }
    }

    // MARK: /proc/diskstats and /sys/block

    /// Totals over the named whole disks; sectors in diskstats are always 512 bytes. A machine with no local disk
    /// (network root, some containers) reads as zero I/O rather than as a failure, which would drop every tick.
    static func diskTotals(diskstats: String, disks: Set<String>) -> DiskIOTotals {
        let text = Bytes(diskstats)
        var totals = DiskIOTotals(readBytes: 0, writeBytes: 0, readOps: 0, writeOps: 0)
        text.forEachLine { line in
            let fields = text.fields(line)
            guard fields.count >= 10, disks.contains(text.string(fields[2])) else { return true }
            totals.readOps &+= text.uint(fields[3]) ?? 0
            totals.readBytes &+= (text.uint(fields[5]) ?? 0) &* 512
            totals.writeOps &+= text.uint(fields[7]) ?? 0
            totals.writeBytes &+= (text.uint(fields[9]) ?? 0) &* 512
            return true
        }
        return totals
    }

    /// The machine's own storage: whole disks backed by a device (so not loop, ram, zram, device-mapper or md, which
    /// would count the same writes twice) that aren't removable, the counterpart of macOS's internal drives. Plain
    /// syscalls, because it runs every pass and FileManager's directory listing cost more than the rest of the
    /// disk sample.
    static func storageDisks(sysBlock: URL) -> Set<String> {
        let root = sysBlock.path
        guard let dir = opendir(root) else { return [] }
        defer { closedir(dir) }
        var disks: Set<String> = []
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard !name.hasPrefix("."), access("\(root)/\(name)/device", F_OK) == 0 else { continue }
            let removable = read("\(root)/\(name)/removable")
            if removable?.first != UInt8(ascii: "1") { disks.insert(name) }
        }
        return disks
    }

    /// Line and field access over a file's bytes. The parsers run every pass, the per-process ones for every
    /// process, and Character-based String splitting made them most of a debug-build pass.
    struct Bytes {
        private let bytes: [UInt8]

        init(_ text: String) {
            bytes = Array(text.utf8)
        }

        var count: Int { bytes.count }

        /// Each line's range, newline excluded, until `body` returns false.
        func forEachLine(_ body: (Range<Int>) -> Bool) {
            bytes.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<UInt8>) in
                guard let base = buffer.baseAddress else { return }
                var start = 0
                while start < buffer.count {
                    let end: Int
                    if let newline = memchr(base + start, 0x0A, buffer.count - start) {
                        end = UnsafePointer<UInt8>(newline.assumingMemoryBound(to: UInt8.self)) - base
                    } else {
                        end = buffer.count
                    }
                    if !body(start..<end) { return }
                    start = end + 1
                }
            }
        }

        /// Ranges of the space- or tab-separated fields in `range`, the first `limit` of them.
        func fields(_ range: Range<Int>, limit: Int = .max) -> [Range<Int>] {
            var fields: [Range<Int>] = []
            var i = range.lowerBound
            while i < range.upperBound, fields.count < limit {
                while i < range.upperBound, Self.isBlank(bytes[i]) { i += 1 }
                let start = i
                while i < range.upperBound, !Self.isBlank(bytes[i]) { i += 1 }
                if i > start { fields.append(start..<i) }
            }
            return fields
        }

        private static func isBlank(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A
        }

        /// A decimal number filling the whole range; nil when anything else is in it or it overflows.
        func uint(_ range: Range<Int>) -> UInt64? {
            guard !range.isEmpty else { return nil }
            return bytes.withUnsafeBufferPointer { Self.number($0.baseAddress!, range) }
        }

        func string(_ range: Range<Int>) -> String {
            String(decoding: bytes[range], as: UTF8.self)
        }

        func hasPrefix(_ prefix: StaticString, _ range: Range<Int>) -> Bool {
            let count = prefix.utf8CodeUnitCount
            guard count <= range.count else { return false }
            let p = prefix.utf8Start
            var i = 0
            while i < count {
                if bytes[range.lowerBound + i] != p[i] { return false }
                i += 1
            }
            return true
        }

        /// True when `range` starts with `word` followed by a space or tab.
        func isWord(_ word: [UInt8], at range: Range<Int>) -> Bool {
            guard word.count < range.count else { return false }
            var i = 0
            while i < word.count {
                if bytes[range.lowerBound + i] != word[i] { return false }
                i += 1
            }
            let next = bytes[range.lowerBound + i]
            return next == 0x20 || next == 0x09
        }

        func equals(_ other: String, _ range: Range<Int>) -> Bool {
            var i = range.lowerBound
            for byte in other.utf8 {
                guard i < range.upperBound, bytes[i] == byte else { return false }
                i += 1
            }
            return i == range.upperBound
        }

        func firstIndex(of byte: UInt8, in range: Range<Int>) -> Int? {
            var i = range.lowerBound
            while i < range.upperBound {
                if bytes[i] == byte { return i }
                i += 1
            }
            return nil
        }

        func lastIndex(of byte: UInt8) -> Int? {
            bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return nil }
                var i = buffer.count - 1
                while i >= 0 {
                    if base[i] == byte { return i }
                    i -= 1
                }
                return nil
            }
        }

        // The per-process parsers below work on raw pointers: they run for every process in every sweep, and in a
        // debug build (what `swift test` and the benchmark run) each Array subscript is a call.

        /// The number after `key` on the line that starts with it, as in `VmSwap:\t  1024 kB`; nil when no line
        /// starts with `key` or no number follows it.
        func number(afterLineStarting key: StaticString) -> UInt64? {
            bytes.withUnsafeBufferPointer { buffer -> UInt64? in
                guard let base = buffer.baseAddress else { return nil }
                var from = 0
                while from < buffer.count {
                    guard let hit = memmem(base + from, buffer.count - from, key.utf8Start, key.utf8CodeUnitCount)
                    else { return nil }
                    let at = UnsafePointer<UInt8>(hit.assumingMemoryBound(to: UInt8.self)) - base
                    if at == 0 || base[at - 1] == 0x0A {
                        var start = at + key.utf8CodeUnitCount
                        while start < buffer.count, Self.isBlank(base[start]) { start += 1 }
                        var end = start
                        while end < buffer.count, !Self.isBlank(base[end]) { end += 1 }
                        return Self.number(base, start..<end)
                    }
                    from = at + 1
                }
                return nil
            }
        }

        /// The numbers at the given ascending positions among the blank-separated fields from `start`; nil where
        /// the field is missing or isn't a number.
        func numbers(from start: Int, at positions: [Int]) -> [UInt64?] {
            bytes.withUnsafeBufferPointer { buffer in
                var result = [UInt64?](repeating: nil, count: positions.count)
                guard let base = buffer.baseAddress else { return result }
                var i = start
                var field = 0
                var next = 0
                while next < positions.count {
                    while i < buffer.count, Self.isBlank(base[i]) { i += 1 }
                    guard i < buffer.count else { break }
                    let fieldStart = i
                    while i < buffer.count, !Self.isBlank(base[i]) { i += 1 }
                    if field == positions[next] {
                        result[next] = Self.number(base, fieldStart..<i)
                        next += 1
                    }
                    field += 1
                }
                return result
            }
        }

        private static func number(_ base: UnsafePointer<UInt8>, _ range: Range<Int>) -> UInt64? {
            guard !range.isEmpty else { return nil }
            var value: UInt64 = 0
            var i = range.lowerBound
            while i < range.upperBound {
                let digit = base[i] &- 0x30
                guard digit < 10 else { return nil }
                let (shifted, o1) = value.multipliedReportingOverflow(by: 10)
                let (sum, o2) = shifted.addingReportingOverflow(UInt64(digit))
                guard !o1, !o2 else { return nil }
                value = sum
                i += 1
            }
            return value
        }
    }
}
#endif
