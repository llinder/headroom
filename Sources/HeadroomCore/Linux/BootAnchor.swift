#if os(Linux)
import Foundation
import Glibc

/// The boot time that process keys are built on. /proc/stat's `btime` is the wall clock minus the time since boot,
/// so it moves whenever the wall clock is stepped (timesyncd or chrony after a resume, `date -s`, a VM resync), and
/// every key would change with it. The first `btime` read after boot is kept in the user's runtime directory with
/// the kernel's boot id, and the recorder and every hook use that one value until the next boot.
///
/// `$XDG_RUNTIME_DIR` is a per-user tmpfs that systemd empties at reboot, and the recorder and the hooks see the
/// same one. Without it (a container, a bare `su`) or a boot id, keys fall back to the live `btime`.
///
/// Keys and `bornSince` stay in one frame, but a key's start is no longer the process's wall-clock start: after a
/// forward step of Δ, `headroom top`, which shows an agent's age as the wall clock minus the key's start, reads Δ
/// high until the next boot. The README says so.
enum BootAnchor {
    static func defaultURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let runtime = environment["XDG_RUNTIME_DIR"], runtime.hasPrefix("/") else { return nil }
        return URL(filePath: runtime, directoryHint: .isDirectory).appending(path: "headroom-boot")
    }

    /// The boot time a hook keys on: the anchor in the caller's runtime directory, the one the recorder keeps, so a
    /// hook started after a clock step still finds the recorder's keys.
    static func hookBootTime(procRoot: String, environment: [String: String]) -> UInt64? {
        bootTime(procRoot: procRoot, anchor: defaultURL(environment: environment))
    }

    static func bootTime(procRoot: String, anchor: URL?) -> UInt64? {
        // The boot id and the anchor are a line each; /proc/stat grows with the core count, and every hook start
        // pays for it. It is read only when this boot has no anchor yet.
        let bootID = anchor == nil
            ? nil
            : LinuxProc.readString(procRoot + "/sys/kernel/random/boot_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let anchor, let bootID, !bootID.isEmpty, let stored = stored(anchor, bootID: bootID) { return stored }
        guard let live = LinuxProc.readString(procRoot + "/stat").flatMap({ LinuxProc.bootTime(stat: $0) }) else {
            return nil
        }
        guard let anchor, let bootID, !bootID.isEmpty else { return live }
        // Written whole to a temporary file, then linked into place: link(2) fails if another process got there
        // first, and its value wins. A file from an earlier boot is replaced.
        let temp = anchor.deletingLastPathComponent().appending(path: ".headroom-boot-\(getpid())-\(UUID().uuidString)")
        defer { unlink(temp.path) }
        guard (try? Data("\(bootID) \(live)\n".utf8).write(to: temp)) != nil else { return live }
        if link(temp.path, anchor.path) == 0 { return live }
        if let stored = stored(anchor, bootID: bootID) { return stored }
        _ = rename(temp.path, anchor.path)
        return live
    }

    private static func stored(_ anchor: URL, bootID: String) -> UInt64? {
        guard let text = LinuxProc.readString(anchor.path) else { return nil }
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == bootID else { return nil }
        return UInt64(fields[1])
    }
}
#endif
