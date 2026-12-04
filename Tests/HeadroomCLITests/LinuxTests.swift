#if os(Linux)
import Foundation
import Glibc
import Testing

@testable import HeadroomCLI
@testable import HeadroomCore

private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "HeadroomCoreTests/Fixtures/linux")

private func fixture(_ path: String) throws -> String {
    try String(contentsOf: fixtures.appending(path: path), encoding: .utf8)
}

/// From the recorded files to the status line, the way the recorder and `headroom statusline` do it: the sampler's
/// reading becomes a live.state file, which the status line reads back.
@Suite struct LinuxPressureStatusLineTests {
    private func statusLine(pressureFile: String, color: Bool = true) throws -> String {
        let memory = try #require(
            MemorySampler.reading(
                meminfo: LinuxProc.meminfo(try fixture("snapshots/meminfo.1")), previous: nil,
                current: LinuxVMCounters(swapins: 0, swapouts: 0, majorFaults: 0, reclaimWrites: 0),
                psi: LinuxProc.psi(try fixture(pressureFile))))
        let dir = FileManager.default.temporaryDirectory.appending(path: "headroom-psi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = Paths(root: dir).liveState
        var writer = try LiveStateWriter(url: url)
        let now = 1_800_000_000.0
        let written = writer.write(
            LiveSnapshot(
                timestamp: now, cpuBusy: 0.25, memUsed: memory.used, memTotal: memory.total, swapUsed: memory.swapUsed,
                diskFree: 300_000_000_000, diskCapacity: 500_000_000_000, pressure: UInt8(memory.pressure.rawValue),
                thermal: 0, limitFlags: 0, activeAgents: 2, idleAgents: 0, battery: nil))
        try #require(written)
        return StatusLineFormatter.format(
            LiveStateReader.read(url: url), now: now, template: StatusLineFormatter.defaultTemplate, color: color,
            quiet: false)
    }

    @Test func criticalMemoryPressureTurnsTheStatusLineRed() throws {
        #expect(try statusLine(pressureFile: "pressure/memory-critical")
            == "\u{1B}[31mmem 8% ⚠\u{1B}[0m · cpu 25% · disk 200G · 2 agents")
    }

    @Test func memoryPressureWarningTurnsItAmber() throws {
        #expect(try statusLine(pressureFile: "pressure/memory-warn")
            == "\u{1B}[33mmem 8% ⚠\u{1B}[0m · cpu 25% · disk 200G · 2 agents")
    }

    @Test func recordedIdleMachineIsPlainWithNoBatterySegment() throws {
        #expect(try statusLine(pressureFile: "proc/pressure/memory") == "mem 8% · cpu 25% · disk 200G · 2 agents")
    }
}

/// The agent hook walks up from its parent to the outermost agent. Here the tree is a /proc built from the recorded
/// files' format: a native Claude Code install, a shell it started, and the hook's parent.
@Suite struct LinuxAgentDetectionTests {
    private static let bootTime: UInt64 = 1_796_226_214

    private func makeTree() throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "headroom-agents-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.copyItem(at: fixtures.appending(path: "proc/stat"), to: root.appending(path: "stat"))
        let home = fm.homeDirectoryForCurrentUser.path
        let uid = getuid()
        func process(_ pid: Int32, ppid: Int32, comm: String, starttime: UInt64, exe: String, argv: [String]) throws {
            let dir = root.appending(path: "\(pid)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let stat = "\(pid) (\(comm)) S \(ppid) \(pid) \(pid) 0 -1 4194304 0 0 0 0 120 30 0 0 20 0 8 0 \(starttime) 0 0 0"
            try stat.write(to: dir.appending(path: "stat"), atomically: true, encoding: .utf8)
            try "Name:\t\(comm)\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nRssAnon:\t  204800 kB\nVmSwap:\t       0 kB\n"
                .write(to: dir.appending(path: "status"), atomically: true, encoding: .utf8)
            try Data(argv.joined(separator: "\0").utf8 + [0]).write(to: dir.appending(path: "cmdline"))
            try "0::/user.slice/user-\(uid).slice/session-3.scope\n".write(to: dir.appending(path: "cgroup"), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: dir.appending(path: "exe").path, withDestinationPath: exe)
        }
        try process(500, ppid: 1, comm: "claude", starttime: 150_000, exe: home + "/.local/share/claude/versions/2.1.3", argv: ["claude"])
        try process(501, ppid: 500, comm: "bash", starttime: 150_100, exe: "/usr/bin/bash", argv: ["/bin/bash", "-c", "make"])
        try process(502, ppid: 501, comm: "make", starttime: 150_200, exe: "/usr/bin/make", argv: ["make"])
        return root
    }

    @Test func hookFindsTheAgentRootAndAgreesWithTheRecorder() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let lookup = { (pid: Int32) in
            ProcessSampler.identity(pid: pid, procRoot: root.path, bootTime: Self.bootTime, ticksPerSecond: 100)
        }
        let spool = Spool(url: root.appending(path: "spool.jsonl"))
        #expect(AgentHook.record(
            tool: "claude", stdin: Data(#"{"session_id":"s1","model":"m"}"#.utf8), parentPid: 502, lookup: lookup,
            spool: spool, now: 100))
        let records = spool.drain().records + spool.drain().records
        let expectedStart = Self.bootTime * 1_000_000 + 150_000 * 10_000
        guard case let .agentSession(_, tool, session, _, rootPid, rootStart) = try #require(records.first) else {
            Issue.record("expected an agent session")
            return
        }
        #expect(tool == "claude" && session == "s1" && rootPid == 500 && rootStart == expectedStart)

        var sampler = ProcessSampler(procRoot: root.path, ticksPerSecond: 100)
        let swept = sampler.sweep()
        let groups = Classifier(rules: .defaults, currentUID: getuid()).classify(swept.map(\.identity))
        let claude = try #require(swept.first { $0.identity.key.pid == 500 }).identity
        #expect(claude.key.start == expectedStart, "the recorder roots the run on the key the hook spooled")
        for pid: Int32 in [501, 502] {
            let descendant = try #require(swept.first { $0.identity.key.pid == pid }, "pid \(pid) is in the sweep")
            #expect(groups[descendant.identity.key] == .agents, "pid \(pid) runs on the agent's behalf")
        }
        #expect(swept.allSatisfy { groups[$0.identity.key] == .agents })
    }
}
#endif
