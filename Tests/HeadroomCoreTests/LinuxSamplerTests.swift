#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import HeadroomCore

/// Recorded on an Ubuntu 24.04 arm64 VM; see Fixtures/linux/README.md.
let linuxFixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/linux")

private func fixture(_ path: String) throws -> String {
    try String(contentsOf: linuxFixtures.appending(path: path), encoding: .utf8)
}

private let gib: UInt64 = 1 << 30

@Suite struct LinuxCPUTests {
    @Test func coreTicksMapIrqStealAndIowait() throws {
        let stat = """
            cpu  9 9 9 9 9 9 9 9 0 0
            cpu0 100 5 50 800 20 3 2 10 7 0
            intr 1 2 3
            """
        #expect(LinuxProc.coreTicks(stat: stat) == [CoreTicks(user: 100, system: 65, idle: 820, nice: 5)])
    }

    @Test func recordedSnapshotsGiveOneReadingPerCore() throws {
        let before = try #require(LinuxProc.coreTicks(stat: try fixture("snapshots/stat.0")))
        let after = try #require(LinuxProc.coreTicks(stat: try fixture("snapshots/stat.1")))
        #expect(before.count == 16)
        // cpu0 recorded 1 tick of system and 99 of idle in the second between the snapshots.
        #expect(after[0] == CoreTicks(user: 102_379, system: 16_405 + 477, idle: 1_393_672 + 68_090, nice: 224))
        let reading = CPUSampler.reading(previous: before, current: after, interval: 1, load: (0, 0, 0))
        #expect(reading.perCoreBusy.count == 16)
        #expect(abs(reading.perCoreBusy[0] - 0.01) < 1e-9)
        #expect(reading.idle > 0.9 && reading.idle <= 1)
        #expect(abs(reading.busySeconds - reading.perCoreBusy.reduce(0, +)) < 1e-9)
    }

    @Test func bootTimeComesFromBtime() throws {
        #expect(LinuxProc.bootTime(stat: try fixture("proc/stat")) == 1_796_226_214)
        #expect(LinuxProc.bootTime(stat: "cpu 1 2 3 4\n") == nil)
    }
}

@Suite struct LinuxMemoryTests {
    private func meminfo(_ name: String = "snapshots/meminfo.1", replacing: [String: String] = [:]) throws -> [String: UInt64] {
        var text = try fixture(name)
        for (old, new) in replacing { text = text.replacingOccurrences(of: old, with: new) }
        return LinuxProc.meminfo(text)
    }

    private func vmstat(_ name: String) throws -> LinuxVMCounters {
        LinuxVMCounters(vmstat: LinuxProc.counters(try fixture(name), names: LinuxVMCounters.names))
    }

    @Test func meminfoIsInBytesAndSkipsPageCounts() throws {
        let m = try meminfo()
        #expect(m["MemTotal"] == 64_639_516 * 1024)
        #expect(m["HugePages_Total"] == nil)
    }

    @Test func recordedReadingMatchesFree() throws {
        let reading = try #require(
            MemorySampler.reading(
                meminfo: try meminfo(), previous: try vmstat("snapshots/vmstat.0"), current: try vmstat("snapshots/vmstat.1"),
                psi: LinuxProc.psi(try fixture("proc/pressure/memory"))))
        #expect(reading.total == 64_639_516 * 1024)
        #expect(reading.used == (64_639_516 - 59_507_800) * 1024)
        #expect(reading.wired == (492_924 + 27_552 + 37_148) * 1024)
        #expect(reading.compressed == 0)
        #expect(reading.app + reading.wired + reading.compressed == reading.used)
        #expect(reading.free == 20_203_936 * 1024)
        #expect(reading.fileBacked == (3_230_136 + 33_585_596) * 1024)
        #expect(reading.memorystatusLevel == 92)
        #expect(reading.swapUsed == 0 && reading.swapTotal == 0)
        #expect(reading.pressure == .normal)
        #expect(reading.pageins == 0 && reading.swapouts == 0)
    }

    @Test func swapAndZswapAreRead() throws {
        let m = try meminfo(replacing: [
            "SwapTotal:             0 kB": "SwapTotal:       8388604 kB",
            "SwapFree:              0 kB": "SwapFree:        6291452 kB",
            "Zswap:                 0 kB": "Zswap:            524288 kB",
        ])
        let reading = try #require(
            MemorySampler.reading(meminfo: m, previous: nil, current: try vmstat("snapshots/vmstat.1"), psi: nil))
        #expect(reading.swapTotal == 8_388_604 * 1024)
        #expect(reading.swapUsed == 2 * gib)
        #expect(reading.compressed == 512 << 20)
        #expect(reading.app + reading.wired + reading.compressed == reading.used)
    }

    @Test func deltasComeFromVmstat() throws {
        let before = LinuxVMCounters(swapins: 10, swapouts: 20, majorFaults: 30, reclaimWrites: 40)
        let after = LinuxVMCounters(swapins: 15, swapouts: 26, majorFaults: 37, reclaimWrites: 48)
        let reading = try #require(MemorySampler.reading(meminfo: try meminfo(), previous: before, current: after, psi: nil))
        #expect((reading.swapins, reading.swapouts, reading.pageins, reading.pageouts) == (5, 6, 7, 8))
    }

    @Test func missingFieldIsNilAndClearsTheBaseline() throws {
        var sampler = MemorySampler()
        let broken = try meminfo(replacing: ["MemAvailable:": "Available:"])
        let high = LinuxVMCounters(swapins: 0, swapouts: 1000, majorFaults: 0, reclaimWrites: 0)
        _ = sampler.record(meminfo: try meminfo(), vmstat: LinuxVMCounters(swapins: 0, swapouts: 0, majorFaults: 0, reclaimWrites: 0), psi: nil)
        #expect(sampler.record(meminfo: broken, vmstat: high, psi: nil) == nil)
        #expect(sampler.record(meminfo: nil, vmstat: high, psi: nil) == nil)
        let next = try #require(sampler.record(meminfo: try meminfo(), vmstat: high, psi: nil))
        #expect(next.swapouts == 0, "a failed read must not turn into a spike")
    }

    /// Runs `sample()` itself over a recorded /proc, so the pressure level has to come from the file it reads.
    @Test func sampleReadsPressureFromProc() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "headroom-psi-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appending(path: "pressure"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for name in ["meminfo", "vmstat"] {
            try fm.copyItem(at: linuxFixtures.appending(path: "proc/\(name)"), to: root.appending(path: name))
        }
        let memory = root.appending(path: "pressure/memory")
        func level(_ pressureFixture: String?) throws -> PressureLevel? {
            try? fm.removeItem(at: memory)
            if let pressureFixture {
                try fm.copyItem(at: linuxFixtures.appending(path: pressureFixture), to: memory)
            }
            var sampler = MemorySampler(procRoot: root.path)
            return sampler.sample()?.pressure
        }
        #expect(try level("proc/pressure/memory") == .normal)
        #expect(try level("pressure/memory-warn") == .warn)
        #expect(try level("pressure/memory-critical") == .critical)
        #expect(try level(nil) == .normal, "no PSI: the fixture's 92% available memory decides")
    }

    @Test func liveSampleIsSane() throws {
        var sampler = MemorySampler()
        let sampled = sampler.sample()
        let reading = try #require(sampled)
        #expect(reading.total > 0 && reading.used <= reading.total)
        #expect(reading.app + reading.wired + reading.compressed == reading.used)
    }
}

@Suite struct LinuxPressureTests {
    private func psi(_ path: String) throws -> LinuxProc.PSI {
        try #require(LinuxProc.psi(try fixture(path)))
    }

    @Test func parsesRecordedFiles() throws {
        #expect(try psi("proc/pressure/memory") == LinuxProc.PSI(someAvg10: 0, someAvg60: 0, fullAvg10: 0, fullAvg60: 0))
        let cpu = try psi("proc/pressure/cpu")
        #expect(cpu.someAvg60 == 0.04 && cpu.fullAvg10 == 0)
        #expect(LinuxProc.psi("") == nil)
    }

    @Test func memoryLevels() throws {
        let total: UInt64 = 100 * gib
        func level(_ path: String) throws -> PressureLevel {
            LinuxPressure.memoryLevel(psi: try psi(path), available: total / 2, total: total)
        }
        #expect(try level("proc/pressure/memory") == .normal)
        #expect(try level("pressure/memory-warn") == .warn)
        #expect(try level("pressure/memory-critical") == .critical)
    }

    @Test func memoryThresholdsAreInclusive() {
        func level(some: Double, full: Double) -> PressureLevel {
            LinuxPressure.memoryLevel(
                psi: LinuxProc.PSI(someAvg10: some, someAvg60: 0, fullAvg10: full, fullAvg60: 0), available: 1, total: 1)
        }
        #expect(level(some: 9.99, full: 0) == .normal)
        #expect(level(some: 10, full: 0) == .warn)
        #expect(level(some: 50, full: 9.99) == .warn)
        #expect(level(some: 50, full: 10) == .critical)
    }

    @Test func withoutPSIAvailableMemoryDecides() {
        let total: UInt64 = 100
        #expect(LinuxPressure.memoryLevel(psi: nil, available: 50, total: total) == .normal)
        #expect(LinuxPressure.memoryLevel(psi: nil, available: 9, total: total) == .warn)
        #expect(LinuxPressure.memoryLevel(psi: nil, available: 4, total: total) == .critical)
        #expect(LinuxPressure.memoryLevel(psi: nil, available: 0, total: 0) == .normal)
    }

    @Test func cpuLevels() throws {
        #expect(LinuxPressure.cpuLevel(psi: try psi("proc/pressure/cpu")) == .normal)
        #expect(LinuxPressure.cpuLevel(psi: try psi("pressure/cpu-critical")) == .critical)
        #expect(LinuxPressure.cpuLevel(psi: LinuxProc.PSI(someAvg10: 40, someAvg60: 0, fullAvg10: nil, fullAvg60: nil)) == .warn)
        #expect(LinuxPressure.cpuLevel(psi: nil) == .normal)
    }

    @Test func criticalCPUPressureFlagsSaturation() throws {
        let memory = try #require(
            MemorySampler.reading(
                meminfo: LinuxProc.meminfo(try fixture("snapshots/meminfo.1")),
                previous: nil, current: LinuxVMCounters(swapins: 0, swapouts: 0, majorFaults: 0, reclaimWrites: 0), psi: nil))
        var cpu = CPUReading(user: 0.2, system: 0.1, idle: 0.7, perCoreBusy: [0.3], load1: 0, load5: 0, load15: 0, busySeconds: 3)
        let config = HeadroomConfig().limits
        #expect(!LimitEvaluator.evaluate(cpu: cpu, memory: memory, thermal: .nominal, logicalCores: 16, config: config).contains(.cpuSaturated))
        cpu.pressure = .warn
        #expect(!LimitEvaluator.evaluate(cpu: cpu, memory: memory, thermal: .nominal, logicalCores: 16, config: config).contains(.cpuSaturated))
        cpu.pressure = .critical
        #expect(LimitEvaluator.evaluate(cpu: cpu, memory: memory, thermal: .nominal, logicalCores: 16, config: config).contains(.cpuSaturated))
    }
}

@Suite struct LinuxDiskTests {
    @Test func storageDisksSkipLoopAndRemovable() {
        #expect(LinuxProc.storageDisks(sysBlock: linuxFixtures.appending(path: "sys/block")) == ["nvme0n1"])
    }

    @Test func totalsCountWholeDisksOnlyInBytes() throws {
        let totals = LinuxProc.diskTotals(diskstats: try fixture("snapshots/diskstats.0"), disks: ["nvme0n1"])
        // Partitions would double count the same writes.
        #expect(totals == DiskIOTotals(readBytes: 22_719_707 * 512, writeBytes: 256_928_332 * 512, readOps: 711_660, writeOps: 3_094_125))
        #expect(LinuxProc.diskTotals(diskstats: try fixture("snapshots/diskstats.0"), disks: []) == DiskIOTotals(readBytes: 0, writeBytes: 0, readOps: 0, writeOps: 0))
    }

    @Test func recordedSecondWroteThroughTheSampler() throws {
        var sampler = DiskSampler()
        let space = DiskSpace(capacity: 100, free: 50, availableImportant: 50)
        _ = sampler.record(totals: LinuxProc.diskTotals(diskstats: try fixture("snapshots/diskstats.0"), disks: ["nvme0n1"]), space: space)
        let reading = try #require(
            sampler.record(totals: LinuxProc.diskTotals(diskstats: try fixture("snapshots/diskstats.1"), disks: ["nvme0n1"]), space: nil))
        #expect(reading.writeBytes == (256_928_980 - 256_928_332) * 512)
        #expect(reading.writeOps == 26)
        #expect(reading.readBytes == 0)
    }

    @Test func tightestFilesystemWins() {
        let root = DiskSpace(capacity: 500, free: 200, availableImportant: 200)
        let home = DiskSpace(capacity: 2000, free: 100, availableImportant: 100)
        #expect(DiskSampler.tightest([root, home]) == home)
        #expect(DiskSampler.tightest([root, nil]) == root)
        #expect(DiskSampler.tightest([nil, nil]) == nil)
    }

    @Test func liveSpaceOfRoot() throws {
        let space = try #require(DiskSampler.space(of: "/"))
        #expect(space.capacity > 0 && space.free <= space.capacity)
        #expect(DiskSampler.space(of: "/nonexistent-\(UUID().uuidString)") == nil)
    }
}

@Suite struct LinuxProcessTests {
    private let procRoot = linuxFixtures.appending(path: "proc").path
    private static let bootTime: UInt64 = 1_796_226_214

    private func sweepFixture() -> [Int32: ProcessUsage] {
        var sampler = ProcessSampler(procRoot: procRoot, ticksPerSecond: 100)
        return Dictionary(uniqueKeysWithValues: sampler.sweep().map { ($0.identity.key.pid, $0) })
    }

    @Test func statParsesCommWithParenthesesAndSpaces() throws {
        let stat = try #require(LinuxProc.pidStat(try fixture("proc/6535/stat")))
        #expect(stat.comm == "(sd-pam)")
        #expect(stat.ppid == 6534 && stat.starttime == 6926)
        let odd = try #require(LinuxProc.pidStat("42 (a) b (c) S 7 0 0 0 -1 0 0 0 0 0 11 22 0 0 20 0 1 0 333 0 0"))
        #expect(odd.comm == "a) b (c" && odd.ppid == 7 && odd.utime == 11 && odd.stime == 22 && odd.starttime == 333)
        #expect(LinuxProc.pidStat("42 (truncated") == nil)
    }

    @Test func statusGivesUidAndFootprint() throws {
        let status = try #require(LinuxProc.pidStatus(try fixture("proc/1238/status")))
        #expect(status == LinuxProc.PidStatus(uid: 0, footprint: 50_032 * 1024))
        let swapped = try #require(LinuxProc.pidStatus("Uid:\t501\t0\t0\t0\nRssAnon:\t 10 kB\nVmSwap:\t 6 kB\n"))
        #expect(swapped == LinuxProc.PidStatus(uid: 501, footprint: 16 * 1024))
        #expect(LinuxProc.pidStatus("Name: x\n") == nil)
    }

    @Test func statusKeysCountOnlyAtTheStartOfALine() throws {
        let status = try #require(LinuxProc.pidStatus("Name:\tUid: 7\nUid:\t501\t0\t0\t0\nRssAnon:\t 10 kB\n"))
        #expect(status == LinuxProc.PidStatus(uid: 501, footprint: 10 * 1024))
        #expect(LinuxProc.pidStatus("Uid:\tx\n") == nil)
        #expect(LinuxProc.pidStatus("Uid:\t99999999999\n") == nil, "beyond UInt32")
    }

    @Test func ioNeedsBothCounts() throws {
        let io = try #require(LinuxProc.pidIO(try fixture("proc/779618/io")))
        #expect(io.read == 0 && io.write == 0)
        let busy = try #require(LinuxProc.pidIO("rchar: 9\nread_bytes: 8192\nwrite_bytes: 4096\ncancelled_write_bytes: 1\n"))
        #expect(busy.read == 8192 && busy.write == 4096)
        #expect(LinuxProc.pidIO("read_bytes: 8192\n") == nil)
        #expect(LinuxProc.pidIO("cancelled_write_bytes: 1\nread_bytes: 1\n") == nil, "a longer key isn't write_bytes")
    }

    @Test func vmstatKeepsOnlyTheNamedCounters() throws {
        let counters = LinuxProc.counters("pswpin 1\npswpin_x 9\nnr_vmscan_write 4\npgmajfault oops\n", names: LinuxVMCounters.names)
        #expect(counters == ["pswpin": 1, "nr_vmscan_write": 4])
    }

    /// procfs files report size 0, so the read grows its buffer until a read leaves room.
    @Test func readReturnsWholeFilesAcrossBufferSizes() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "headroom-read-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in [0, 1, 4095, 4096, 4097, 8192, 20_000] {
            let bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
            let url = dir.appending(path: "f\(size)")
            try Data(bytes).write(to: url)
            #expect(LinuxProc.read(url.path) == bytes, "size \(size)")
            #expect(LinuxProc.read(url.path, singleOpen: true) == bytes, "size \(size), single_open path")
        }
        #expect(LinuxProc.read(dir.appending(path: "missing").path) == nil)
        #expect(LinuxProc.read(dir.path) == nil, "a directory can't be read")
        let status = try #require(LinuxProc.readString("/proc/self/status"))
        #expect(status.hasSuffix("\n") && status.contains("VmSwap:"))
    }

    /// `/proc/<pid>/smaps` is a multi-record seq_file: each read returns at most a page, cut at a record boundary,
    /// so a reader that stops at the first short read loses everything past about 4 KB.
    @Test func readContinuesPastShortReadsOfMultiRecordProcFiles() throws {
        func readToEOF(_ path: String) -> [UInt8]? {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var out: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = chunk.withUnsafeMutableBytes { Glibc.read(fd, $0.baseAddress!, $0.count) }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return n == 0 ? out : nil }
                out += chunk[..<n]
            }
        }
        // The test process's own maps change between two reads while other tests run in parallel. An idle child's
        // smaps, about 12 KB of per-mapping records, keeps its mappings, but its page counters (Rss, Pss, Shared_*,
        // Private_*, Referenced) move whenever another process maps or unmaps the same shared libraries. Only what
        // describes each mapping is compared, its header line, sizes and flags: a reader that stops early still loses
        // whole records.
        func steady(_ bytes: [UInt8]) -> [Substring] {
            let kept: Set<Substring> = ["Size:", "KernelPageSize:", "MMUPageSize:", "VmFlags:"]
            return String(decoding: bytes, as: UTF8.self).split(separator: "\n").filter { line in
                let key = line.prefix { $0 != " " }
                return !key.hasSuffix(":") || kept.contains(key)
            }
        }
        let sleep = try #require(
            (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map { "\($0)/sleep" }
                .first { FileManager.default.isExecutableFile(atPath: $0) })
        let sleeper = Process()
        sleeper.executableURL = URL(filePath: sleep)
        sleeper.arguments = ["60"]
        try sleeper.run()
        defer { sleeper.terminate() }
        let path = "/proc/\(sleeper.processIdentifier)/smaps"
        // The dynamic loader maps the child's libraries after exec; wait up to 2 s for them.
        var loaded = 0
        for _ in 0..<100 {
            loaded = readToEOF(path)?.count ?? 0
            if loaded > 4096 { break }
            usleep(20_000)
        }
        try #require(loaded > 4096, "\(path) must be over a page to test anything")
        // A mapping can still change between two reads (a VMA split or merged), so allow a few tries.
        var matched = false
        var last: (read: Int, eof: Int) = (0, 0)
        for attempt in 0..<10 where !matched {
            if attempt > 0 { usleep(20_000) }
            let expected = try #require(readToEOF(path))
            let got = try #require(LinuxProc.read(path))
            last = (got.count, expected.count)
            matched = steady(got) == steady(expected)
        }
        #expect(matched, "\(path): read \(last.read) bytes, read to EOF \(last.eof)")
    }

    @Test func kernelThreadsAreLeftToTheSystemRemainder() {
        let swept = sweepFixture()
        #expect(swept[2] == nil, "kthreadd")
        #expect(Set(swept.keys) == [1, 1238, 1519, 2526, 6535, 779_618])
    }

    @Test func identityFallsBackToArgvAndUntruncatesComm() throws {
        let swept = sweepFixture()
        let shim = try #require(swept[1519]).identity
        #expect(shim.path == "/usr/bin/containerd-shim-runc-v2", "exe is root's, so argv[0] stands in")
        #expect(shim.name == "containerd-shim-runc-v2", "comm stops at 15 bytes")
        #expect(shim.ppid == 1 && shim.uid == 0)
        let sleep = try #require(swept[779_618]).identity
        #expect(sleep.path == "/usr/bin/sleep" && sleep.name == "sleep" && sleep.uid == 1002)
        #expect(try #require(swept[6535]).identity.name == "(sd-pam)")
        #expect(try #require(swept[1]).identity.path == "/sbin/init")
    }

    @Test func keysAreWallMicrosFromBtime() throws {
        let kubelet = try #require(sweepFixture()[2526])
        #expect(kubelet.identity.key.start == Self.bootTime * 1_000_000 + 1099 * 10_000)
        let lookedUp = try #require(
            ProcessSampler.identity(pid: 2526, procRoot: procRoot, bootTime: Self.bootTime, ticksPerSecond: 100))
        #expect(lookedUp.key == kubelet.identity.key, "hooks and the recorder must agree on the key")
    }

    @Test func containerCgroupsAreMarked() throws {
        let swept = sweepFixture()
        #expect(try #require(swept[2526]).identity.containerized, "kubelet inside a Kind node")
        #expect(try !#require(swept[1519]).identity.containerized)
        #expect(try !#require(swept[1238]).identity.containerized, "docker.service is the engine, not a container")
        #expect(LinuxProc.isContainerCgroup("0::/kubepods.slice/kubepods-burstable.slice/cri-containerd-1.scope\n"))
        #expect(LinuxProc.isContainerCgroup("12:memory:/docker/0123abcd\n"))
        #expect(LinuxProc.isContainerCgroup("0::/user.slice/user-1000.slice/user@1000.service/user.slice/libpod-ab.scope\n"))
        #expect(!LinuxProc.isContainerCgroup("0::/user.slice/user-1000.slice/session-3.scope\n"))
    }

    @Test func footprintAndAttribution() throws {
        let swept = sweepFixture()
        let dockerd = try #require(swept[1238])
        #expect(dockerd.footprint == 50_032 * 1024)
        #expect(dockerd.attributed, "CPU and memory are readable for every process")
        #expect(dockerd.cpuSeconds == 0, "first sight has no baseline")
    }

    @Test func linuxDefaultsClassifyTheRecordedTree() {
        let swept = sweepFixture()
        let classifier = Classifier(rules: .defaults, currentUID: 1002)
        let groups = classifier.classify(swept.values.map(\.identity))
        func group(_ pid: Int32) -> WorkloadGroup? { swept[pid].flatMap { groups[$0.identity.key] } }
        #expect(group(1238) == .containers)
        #expect(group(1519) == .containers)
        #expect(group(2526) == .containers)
        #expect(group(1) == .system)
        #expect(group(779_618) == .other)
    }

    /// A copy of the recorded tree whose files the test can rewrite between sweeps. Contents only: copyItem also
    /// copies extended attributes, which fails where the checkout carries ACLs the temp filesystem refuses.
    private func scratchTree() throws -> URL {
        let fm = FileManager.default
        let source = linuxFixtures.appending(path: "proc")
        let dir = fm.temporaryDirectory.appending(path: "headroom-proc-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for relative in try fm.subpathsOfDirectory(atPath: source.path) {
            let from = source.appending(path: relative)
            let to = dir.appending(path: relative)
            if let target = try? fm.destinationOfSymbolicLink(atPath: from.path) {
                try fm.createSymbolicLink(atPath: to.path, withDestinationPath: target)
            } else if (try from.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
                try fm.createDirectory(at: to, withIntermediateDirectories: true)
            } else {
                try Data(contentsOf: from).write(to: to)
            }
        }
        return dir
    }

    private func rewriteStat(_ root: URL, pid: Int32, utime: UInt64? = nil, starttime: UInt64? = nil) throws {
        let url = root.appending(path: "\(pid)/stat")
        let text = try String(contentsOf: url, encoding: .utf8)
        let close = try #require(text.lastIndex(of: ")"))
        var fields = text[text.index(after: close)...].split(separator: " ").map(String.init)
        if let utime { fields[11] = String(utime) }
        if let starttime { fields[19] = String(starttime) }
        try (String(text[...close]) + " " + fields.joined(separator: " ")).write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func secondSweepReportsDeltas() throws {
        let root = try scratchTree()
        defer { try? FileManager.default.removeItem(at: root) }
        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100)
        _ = sampler.sweep()
        try rewriteStat(root, pid: 779_618, utime: 50)
        try "read_bytes: 8192\nwrite_bytes: 4096\n".write(to: root.appending(path: "779618/io"), atomically: true, encoding: .utf8)
        let second = Dictionary(uniqueKeysWithValues: sampler.sweep().map { ($0.identity.key.pid, $0) })
        let sleep = try #require(second[779_618])
        #expect(sleep.cpuSeconds == 0.5)
        #expect(sleep.diskWriteBytes == 4096 && sleep.diskReadBytes == 8192)
        #expect(try #require(second[1238]).diskWriteBytes == 0, "no io file: no disk attribution")
    }

    /// A process that starts as root and drops to the user's uid has no readable `io` at first. When it becomes
    /// readable, the counters cover the whole lifetime, so that sweep sets the baseline and reports nothing.
    @Test func ioThatBecomesReadableStartsABaseline() throws {
        let root = try scratchTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let io = root.appending(path: "1238/io")
        #expect(!FileManager.default.fileExists(atPath: io.path), "the fixture's 1238 has no io file")
        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100)
        func usage() throws -> ProcessUsage { try #require(sampler.sweep().first { $0.identity.key.pid == 1238 }) }
        _ = try usage()
        try "read_bytes: 900000000\nwrite_bytes: 700000000\n".write(to: io, atomically: true, encoding: .utf8)
        let first = try usage()
        #expect(first.diskReadBytes == 0 && first.diskWriteBytes == 0, "lifetime I/O is not one interval's")
        try "read_bytes: 900008192\nwrite_bytes: 700004096\n".write(to: io, atomically: true, encoding: .utf8)
        let next = try usage()
        #expect(next.diskReadBytes == 8192 && next.diskWriteBytes == 4096)
    }

    @Test func kernelThreadsAreSkippedWithoutRereadingUntilTheyExit() throws {
        let root = try scratchTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let kthread = root.appending(path: "2")
        func becomeUserProcess() throws {
            try? fm.removeItem(at: kthread)
            try fm.createDirectory(at: kthread, withIntermediateDirectories: true)
            for name in ["stat", "status", "cmdline", "cgroup"] {
                try Data(contentsOf: root.appending(path: "779618/\(name)")).write(to: kthread.appending(path: name))
            }
        }
        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100)
        func sweptPids() -> Set<Int32> { Set(sampler.sweep().map(\.identity.key.pid)) }
        #expect(!sweptPids().contains(2))
        try becomeUserProcess()
        #expect(!sweptPids().contains(2), "a pid known to be a kernel thread isn't read again")
        try fm.removeItem(at: kthread)
        #expect(!sweptPids().contains(2))
        try becomeUserProcess()
        #expect(sweptPids().contains(2), "once the pid was gone, it is read afresh")
    }

    private func setBootTime(_ root: URL, _ bootTime: UInt64) throws {
        let url = root.appending(path: "stat")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        try lines.map { $0.hasPrefix("btime ") ? "btime \(bootTime)" : String($0) }.joined(separator: "\n")
            .write(to: url, atomically: true, encoding: .utf8)
    }

    /// chrony stepping the clock moves /proc/stat's btime. The keys must not move with it, or every agent run ends
    /// and restarts without its labels, and a process born just before the last sweep looks newly born.
    @Test func keysHoldStillWhenTheWallClockIsStepped() throws {
        let root = try scratchTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "sys/kernel/random"), withIntermediateDirectories: true)
        try "6f1c0d6e-1111-4d2e-9a0b-000000000001\n".write(
            to: root.appending(path: "sys/kernel/random/boot_id"), atomically: true, encoding: .utf8)
        let runtime = root.appending(path: "run-user")
        try fm.createDirectory(at: runtime, withIntermediateDirectories: true)
        let anchor = try #require(BootAnchor.defaultURL(environment: ["XDG_RUNTIME_DIR": runtime.path]))
        #expect(BootAnchor.defaultURL(environment: [:]) == nil)
        #expect(BootAnchor.defaultURL(environment: ["XDG_RUNTIME_DIR": "relative"]) == nil)

        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100, bootAnchor: anchor)
        func key(_ pid: Int32) throws -> ProcessKey {
            try #require(sampler.sweep().first { $0.identity.key.pid == pid }).identity.key
        }
        let before = try key(779_618)
        let bootTime = try #require(BootAnchor.bootTime(procRoot: root.path, anchor: anchor))
        try setBootTime(root, bootTime + 30)
        #expect(try key(779_618) == before, "a 30 s forward step keeps the key")
        func hookKey(_ environment: [String: String]) throws -> ProcessKey {
            try #require(
                ProcessSampler.identity(
                    pid: 779_618, procRoot: root.path,
                    bootTime: BootAnchor.hookBootTime(procRoot: root.path, environment: environment), ticksPerSecond: 100)
            ).key
        }
        #expect(try hookKey(["XDG_RUNTIME_DIR": runtime.path]) == before, "a hook started after the step joins the recorder's key")
        #expect(try hookKey([:]) != before, "without the runtime directory a hook can only key on the live btime")

        let stat = root.appending(path: "stat")
        try fm.moveItem(at: stat, to: root.appending(path: "stat.away"))
        #expect(BootAnchor.bootTime(procRoot: root.path, anchor: anchor) == bootTime, "an anchored read skips /proc/stat")
        try fm.moveItem(at: root.appending(path: "stat.away"), to: stat)

        try "6f1c0d6e-2222-4d2e-9a0b-000000000002\n".write(
            to: root.appending(path: "sys/kernel/random/boot_id"), atomically: true, encoding: .utf8)
        #expect(BootAnchor.bootTime(procRoot: root.path, anchor: anchor) == bootTime + 30, "a new boot takes a new anchor")
        #expect(try String(contentsOf: anchor, encoding: .utf8).hasPrefix("6f1c0d6e-2222"))
        #expect(BootAnchor.bootTime(procRoot: root.path, anchor: nil) == bootTime + 30, "no runtime dir: live btime")
    }

    @Test func pidReuseIsANewProcess() throws {
        let root = try scratchTree()
        defer { try? FileManager.default.removeItem(at: root) }
        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100)
        let first = try #require(sampler.sweep().first { $0.identity.key.pid == 779_618 }).identity.key
        try rewriteStat(root, pid: 779_618, utime: 9000, starttime: 1_600_000)
        let reused = try #require(sampler.sweep().first { $0.identity.key.pid == 779_618 })
        #expect(reused.identity.key != first)
        #expect(!sampler.isTracked(first))
    }

    @Test func liveSweepSeesThisProcess() throws {
        var sampler = ProcessSampler()
        _ = sampler.sweep()
        let me = try #require(sampler.sweep().first { $0.identity.key.pid == getpid() })
        #expect(me.footprint > 0 && me.attributed)
        let identity = try #require(ProcessSampler.identity(pid: getpid()))
        #expect(identity.key == me.identity.key)
    }

    @Test func selfUsageIsReadable() throws {
        let usage = try #require(ProcessSampler.selfUsage())
        #expect(usage.cpu > 0 && usage.footprint > 0)
    }
}

@Suite struct LinuxBatteryTests {
    private func reading(_ name: String) -> BatteryReading? {
        BatterySampler.reading(powerSupply: linuxFixtures.appending(path: "power_supply/\(name)"))
    }

    @Test func dischargingLaptopIgnoresThePeripheral() {
        #expect(reading("low-on-battery") == BatteryReading(percent: 15, charging: false, onAC: false))
    }

    @Test func chargingOnMains() {
        #expect(reading("charging") == BatteryReading(percent: 64, charging: true, onAC: true))
    }

    @Test func fullOnUSBCIsOnExternalPower() {
        #expect(reading("full-on-usb-c") == BatteryReading(percent: 100, charging: false, onAC: true))
    }

    @Test func peripheralOrUPSAloneIsNoBattery() {
        #expect(reading("peripheral-and-ups") == nil)
        #expect(reading("absent") == nil)
    }

    @Test func machineWithoutPowerSuppliesHasNone() {
        #expect(reading("missing-\(UUID().uuidString)") == nil)
    }
}

@Suite struct SuspendDetectorTests {
    private func observe(_ readings: [ClockReading]) -> [[PowerEvent]] {
        var detector = SuspendDetector(pollInterval: 2)
        return readings.map { detector.observe($0) }
    }

    private func describe(_ events: [PowerEvent]) -> [String] {
        events.map {
            switch $0 {
            case .willSleep(let t): "sleep \(Int(t))"
            case .didWake(let t): "wake \(Int(t))"
            case .clockJump(let start, let end): "jump \(Int(start))-\(Int(end))"
            }
        }
    }

    @Test func steadyClocksReportNothing() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 1002, monotonic: 52, boottime: 62),
        ])
        #expect(events.joined().isEmpty)
    }

    @Test func suspendIsASleepThenAWake() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 1002 + 600, monotonic: 52, boottime: 62 + 600),
        ])
        #expect(describe(events[1]) == ["sleep 1002", "wake 1602"])
    }

    @Test func shortSuspendIsNoise() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 1002.5, monotonic: 52, boottime: 62.5),
        ])
        #expect(events[1].isEmpty)
    }

    @Test func forwardClockStepIsAGap() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 1002 + 3600, monotonic: 52, boottime: 62),
        ])
        #expect(describe(events[1]) == ["jump 1002-4602"])
    }

    @Test func backwardStepAndSmallSlewAreIgnored() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 900, monotonic: 52, boottime: 62),
            ClockReading(wall: 908, monotonic: 54, boottime: 64),
        ])
        #expect(events.joined().isEmpty)
    }

    @Test func frozenVMIsAGap() {
        let events = observe([
            ClockReading(wall: 1000, monotonic: 50, boottime: 60),
            ClockReading(wall: 1122, monotonic: 172, boottime: 182),
        ])
        #expect(describe(events[1]) == ["jump 1002-1122"])
    }
}

@Suite struct LinuxMachineTests {
    @Test func sha256MatchesTheStandardVectors() {
        func hex(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
        #expect(hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(hex("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu")
            == "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1")
        #expect(hex(String(repeating: "a", count: 1_000_000))
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    @Test func machineIdIsTheSameHashAsOnMacOS() {
        let info = MachineInfo(model: "m7g.4xlarge", chip: "", serialHash: "abc", perfCores: 16, effCores: 0, ramBytes: 0, diskBytes: 0)
        #expect(info.machineId == "6c0f5dad08c56b6f")
    }

    @Test func currentMachineIsDescribed() {
        let info = MachineInfo.current()
        #expect(!info.model.isEmpty && !info.chip.isEmpty)
        #expect(info.perfCores > 0 && info.effCores == 0 && info.ramBytes > 0)
        #expect(info.serialHash.count == 64)
    }

    @Test func cpuModelNameIsReadOnX86Only() {
        #expect(MachineInfo.cpuModelName("processor\t: 0\nmodel name\t: AMD EPYC 9R14\n") == "AMD EPYC 9R14")
        #expect(MachineInfo.cpuModelName("processor\t: 0\nCPU implementer\t: 0x41\n") == nil)
    }

    @Test func bootTimeIsKnown() {
        #expect(GapDetector.bootTime() > 1_000_000_000)
        #expect(GapDetector.lastSleepWake().sleep == nil)
    }
}
#endif
