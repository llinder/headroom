import Foundation
import Testing

@testable import HeadroomCore

struct SamplingBenchmarkTests {
    // Wall-clock budgets are flaky on a loaded machine, so they only run under `make bench`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HEADROOM_BENCH"] == "1", "wall-clock budget; run via make bench")) func samplingPassBudget() {
        var pipeline = SamplingPipeline(classifier: Classifier(rules: .defaults, currentUID: getuid()), config: HeadroomConfig())
        pipeline.discard()
        #if os(Linux)
        let processCount = ProcessSampler.listPids(procRoot: "/proc").count
        #else
        var counter = ProcessSampler()
        let processCount = counter.sweep().count
        #endif
        #if os(Linux)
        let budget = budgetPerPass + budgetPerProcess * processCount
        #else
        let budget = budgetPerProcess * processCount
        #endif

        // The median of batch means, so one batch slowed by other tests running in parallel can't fail the run.
        let batches = 10
        let passesPerBatch = 100
        var recorded = 0
        var batchMeans: [Duration] = []
        let clock = ContinuousClock()
        for batch in 0..<batches {
            let start = clock.now
            for pass in 0..<passesPerBatch {
                let i = batch * passesPerBatch + pass
                let tick = pipeline.sample(
                    now: Double(i * 10), interval: 10, refreshSpace: i % 6 == 0, thermal: ThermalLevel.current())
                if tick.tick != nil { recorded += 1 }
            }
            batchMeans.append((clock.now - start) / passesPerBatch)
        }
        batchMeans.sort()
        let median = (batchMeans[batches / 2 - 1] + batchMeans[batches / 2]) / 2
        #expect(recorded == batches * passesPerBatch)
        #expect(median <= budget, "median sampling pass \(median) for \(processCount) processes, budget \(budget)")
    }

    // The pass sweeps every readable process, so its cost grows with the process count; a fixed 5 ms cap flaked
    // as a dev machine got busier. Measured in a debug build (what `swift test` runs) on an M-series machine:
    // 3.4–3.6 ms for ~410 swept processes (~8.5 µs each) when quiet, 4.7–5.1 ms for ~430 (~11 µs each) under
    // load average 4. Release is about half that. 20 µs leaves about 2× headroom at the loaded rate.
    #if os(Linux)
    // Per /proc pid entry, not per swept process: the sweep lists kernel threads too, a few hundred on a host and
    // none in a container's own pid namespace. Reading a process's `stat` and `status` costs about 13 µs in the
    // kernel alone, before any Swift runs, so the macOS per-process budget can't hold. Measured in a debug build
    // on a 16 vCPU Graviton3 host at load average 2–4, about 420 entries, half of them kernel threads: 8.2–8.5 ms
    // (about 20 µs each) with kernel threads cached, 11.0–11.3 ms without. 50 µs leaves about 2.5× headroom.
    private let budgetPerProcess = Duration.microseconds(50)
    // A pass also has a cost that doesn't grow with the process count: /proc/stat, meminfo, vmstat, diskstats, the
    // PSI files, statvfs and the pipeline itself. In a container with its own pid namespace (5 or 6 entries) it is
    // nearly the whole pass, which measured 0.94–1.8 ms on the same host, so a per-entry budget alone fails there.
    // 5 ms keeps about 2.9× headroom in the container and adds about a quarter to the host's budget.
    private let budgetPerPass = Duration.milliseconds(5)
    #else
    private let budgetPerProcess = Duration.microseconds(20)
    #endif
}

struct SamplingPipelineTests {
    @Test func firstSampleHasNoBaselineThenTicksFlow() throws {
        #if os(Linux)
        // The top-five lists need five processes, and a container's own pid namespace can hold fewer.
        let sleepers = try (0..<5).map { _ in
            let sleeper = Process()
            sleeper.executableURL = URL(filePath: "/bin/sleep")
            sleeper.arguments = ["60"]
            try sleeper.run()
            return sleeper
        }
        defer { sleepers.forEach { $0.terminate() } }
        #endif
        var pipeline = SamplingPipeline(classifier: Classifier(rules: .defaults, currentUID: getuid()), config: HeadroomConfig())
        #expect(pipeline.sample(now: 0, interval: 10, refreshSpace: true, thermal: .nominal).tick == nil)
        let second = pipeline.sample(now: 10, interval: 10, refreshSpace: false, thermal: .fair).tick
        let tick = try #require(second)
        #expect(tick.ts == 10)
        #expect(tick.thermal == .fair)
        #expect(tick.disk.capacity > 0)
        #expect(tick.memory.total > 0)
        #expect(tick.groups[.system] != nil)
        #expect(tick.groups.values.reduce(0) { $0 + $1.procCount } > 1)
        #expect(tick.topByCPU.count == 5 && tick.topByMemory.count == 5)
        #expect(tick.selfCPU == 0 && tick.selfFootprint == 0)
        #expect((tick.battery == nil) == (BatterySampler.read() == nil))
    }

    @Test func discardSetsTheBaseline() {
        var pipeline = SamplingPipeline(classifier: Classifier(rules: .defaults, currentUID: getuid()), config: HeadroomConfig())
        pipeline.discard()
        #expect(pipeline.sample(now: 10, interval: 10, refreshSpace: true, thermal: .nominal).tick != nil)
    }

    /// The first sample has no CPU baseline, so its tick is nil; the agent update must still come back, or a
    /// run that ended on such a tick would never be closed.
    @Test func unsampledTickStillReportsAgents() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "headroom-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let agent = dir.appending(path: "claude")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: agent.path)

        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("claude"), strdup("30"), nil]
        defer { argv.forEach { free($0) } }
        #expect(posix_spawn(&pid, agent.path, nil, nil, argv, environ) == 0)
        defer {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }

        var pipeline = SamplingPipeline(classifier: Classifier(rules: .defaults, currentUID: getuid()), config: HeadroomConfig())
        let first = pipeline.sample(now: 0, interval: 10, refreshSpace: true, thermal: .nominal)
        #expect(first.tick == nil)
        // The run's root is the topmost agent above the child, which is an outer agent when tests run under one.
        #expect(!first.agents.started.isEmpty)
        #expect(first.agents.started.count == first.agents.live.count)
    }
}
