#if os(Linux)
import Foundation
import Glibc

extension DiskSampler {
    /// Space on `/` or on the home directory's filesystem, whichever has less left. They are usually the same
    /// filesystem; when they aren't, the fuller one is the one that runs out first.
    static func readSpace() -> DiskSpace? {
        tightest([space(of: "/"), space(of: FileManager.default.homeDirectoryForCurrentUser.path)])
    }

    static func tightest(_ spaces: [DiskSpace?]) -> DiskSpace? {
        spaces.compactMap { $0 }.min { $0.free < $1.free }
    }

    /// Free is what an unprivileged user can still write (f_bavail), which leaves out the root reserve. Linux has
    /// no purgeable space to add back, so the important-usage figure is the same.
    static func space(of path: String) -> DiskSpace? {
        var stats = statvfs()
        guard statvfs(path, &stats) == 0 else { return nil }
        let unit = UInt64(stats.f_frsize)
        let free = UInt64(stats.f_bavail) * unit
        return DiskSpace(capacity: UInt64(stats.f_blocks) * unit, free: free, availableImportant: free)
    }

    static func ioTotals() -> DiskIOTotals? {
        guard let diskstats = LinuxProc.readString("/proc/diskstats") else { return nil }
        return LinuxProc.diskTotals(
            diskstats: diskstats, disks: LinuxProc.storageDisks(sysBlock: URL(filePath: "/sys/block", directoryHint: .isDirectory)))
    }
}
#endif
