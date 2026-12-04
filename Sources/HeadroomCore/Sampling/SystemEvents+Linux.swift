#if os(Linux)
import Dispatch
import Foundation
import Glibc

/// Readings of the three clocks at one moment, in seconds. CLOCK_BOOTTIME counts through a suspend and
/// CLOCK_MONOTONIC doesn't; the wall clock can be stepped.
public struct ClockReading: Sendable, Equatable {
    public var wall: Double
    public var monotonic: Double
    public var boottime: Double

    public init(wall: Double, monotonic: Double, boottime: Double) {
        self.wall = wall
        self.monotonic = monotonic
        self.boottime = boottime
    }

    static func now() -> ClockReading? {
        func read(_ clock: clockid_t) -> Double? {
            var ts = timespec()
            guard clock_gettime(clock, &ts) == 0 else { return nil }
            return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
        }
        guard let wall = read(CLOCK_REALTIME), let monotonic = read(CLOCK_MONOTONIC), let boottime = read(CLOCK_BOOTTIME)
        else { return nil }
        return ClockReading(wall: wall, monotonic: monotonic, boottime: boottime)
    }
}

/// Turns successive clock readings into power events. Pure, so tests feed it readings.
public struct SuspendDetector: Sendable {
    /// Shorter suspends are clock noise.
    static let minimumSuspend = 1.0
    /// A jump shorter than one recorder tick loses no sample, so it isn't a gap.
    static let minimumJump = 10.0

    private let pollInterval: Double
    private var last: ClockReading?

    public init(pollInterval: Double) {
        self.pollInterval = pollInterval
    }

    public mutating func observe(_ now: ClockReading) -> [PowerEvent] {
        defer { last = now }
        guard let last else { return [] }
        let awake = now.monotonic - last.monotonic
        let suspended = (now.boottime - now.monotonic) - (last.boottime - last.monotonic)
        var events: [PowerEvent] = []
        // Found at the first poll after resume, so the wake is now and the sleep began `suspended` earlier.
        if suspended >= Self.minimumSuspend {
            events += [.willSleep(now.wall - suspended), .didWake(now.wall)]
        }
        // Wall time that passed beyond the time the machine was running or suspended is a forward clock step.
        let step = (now.wall - last.wall) - (now.boottime - last.boottime)
        if step >= Self.minimumJump {
            events.append(.clockJump(start: now.wall - step, end: now.wall))
        }
        // Monotonic time well past the poll interval means this process, or the VM under it, was frozen.
        let frozen = awake - pollInterval
        if frozen >= Self.minimumJump {
            events.append(.clockJump(start: now.wall - frozen, end: now.wall))
        }
        return events
    }
}

/// Linux has no sleep notification without D-Bus (logind), so suspends are found after the fact by polling the
/// clocks on the main queue. Each suspend arrives as a sleep and a wake back to back, at the first poll after resume.
@MainActor
public final class PowerMonitor {
    static let pollInterval = 2.0

    private let handler: @MainActor (PowerEvent) -> Void
    private var detector = SuspendDetector(pollInterval: PowerMonitor.pollInterval)
    private var timer: (any DispatchSourceTimer)?

    public init(handler: @escaping @MainActor (PowerEvent) -> Void) {
        self.handler = handler
    }

    /// False when the clocks can't be read; sleep and wake then go unrecorded.
    @discardableResult
    public func start() -> Bool {
        guard timer == nil else { return true }
        guard let first = ClockReading.now() else { return false }
        _ = detector.observe(first)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        timer.resume()
        self.timer = timer
        return true
    }

    private func poll() {
        guard let now = ClockReading.now() else { return }
        for event in detector.observe(now) { handler(event) }
    }
}
#endif
