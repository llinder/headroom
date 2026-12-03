import Foundation
import HeadroomCore

enum Report {
    private static let defaultDays = 30

    static func run(
        since: Date?, until: Date?, machine: String?, file: String?, paths: Paths, now: Date,
        calendar: Calendar = .current, current: MachineInfo = .current(), out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        // There is nothing to report without a database, so unlike `status` this is an error.
        guard FileManager.default.fileExists(atPath: paths.database.path) else {
            err("no data yet — run `headroom install`")
            return 1
        }
        if let since, until == nil, calendar.startOfDay(for: since) > calendar.startOfDay(for: now) {
            err("headroom: --since is in the future")
            return 1
        }
        guard let range = range(since: since, until: until, now: now, calendar: calendar) else {
            err("headroom: --since must be on or before --until")
            return 1
        }

        let (config, configWarning) = HeadroomConfig.load(from: paths.config)
        let (tiers, tiersWarning) = Tiers.load(from: paths.tiers)
        let (baseline, baselineWarning) = Baseline.load(from: paths.baseline)
        for warning in [configWarning, tiersWarning, baselineWarning].compactMap({ $0 }) { err("headroom: \(warning)") }

        let model: ReportModel
        do {
            let queries = Queries(db: try Database(path: paths.database.path, readOnly: true))
            let known = try queries.machines()
            guard !known.isEmpty else {
                err("no data yet — run `headroom install`")
                return 1
            }
            let id: String
            if let prefix = machine {
                let matches = known.filter { $0.machineId.hasPrefix(prefix) }
                guard matches.count == 1, let match = matches.first else {
                    err(matches.isEmpty ? "headroom: no machine id starts with \(prefix)" : "headroom: more than one machine id starts with \(prefix)")
                    return 1
                }
                id = match.machineId
            } else if known.contains(where: { $0.machineId == current.machineId }) {
                id = current.machineId
            } else {
                id = try queries.mostRecentMachineId() ?? known[0].machineId
            }
            model = try ReportModel.build(
                queries: queries, machineId: id, from: range.start, to: range.end, config: config, tiers: tiers,
                baseline: baseline, calendar: calendar, now: now, currentMachine: current)
            #if os(Linux)
            // The PDF is drawn with CoreGraphics and CoreText. The data is complete, so a Mac can render it. The
            // database is in WAL mode, so a plain copy while the recorder runs can miss recent pages; `.backup`
            // takes a consistent copy.
            _ = model
            let backup = backupCommand(
                database: paths.database.path, home: FileManager.default.homeDirectoryForCurrentUser.path,
                machine: String(id.prefix(8)))
            err(
                "headroom: the PDF report needs macOS; take a copy of the database with `\(backup)`, put it on a Mac "
                    + "as headroom.db in a folder of its own, and run "
                    + "`HEADROOM_ROOT=<that folder> headroom report --machine \(id.prefix(8))` there")
            return 1
            #endif
        } catch {
            switch error {
            case let .open(message), let .sqlite(_, message): err("database unreadable: \(message)")
            }
            return 1
        }

        #if !os(Linux)
        let url = URL(filePath: file ?? defaultFileName(now: now, calendar: calendar))
        do {
            try PDFReport.render(model, to: url)
        } catch {
            switch error {
            case let .cannotCreate(path): err("headroom: could not write \(path)")
            }
            return 1
        }
        out("wrote \(url.path)")
        return 0
        #endif
    }

    /// `since` and `until` are whole local days and both are included; the end is the midnight after `until`.
    /// Without flags the range is the last 30 days, ending at the end of today.
    static func range(since: Date?, until: Date?, now: Date, calendar: Calendar) -> DateInterval? {
        let lastDay = calendar.startOfDay(for: until ?? now)
        guard let end = calendar.date(byAdding: .day, value: 1, to: lastDay) else { return nil }
        let start = since.map { calendar.startOfDay(for: $0) } ?? calendar.date(byAdding: .day, value: -defaultDays, to: end)
        guard let start, start < end else { return nil }
        return DateInterval(start: start, end: end)
    }

    private static func defaultFileName(now: Date, calendar: Calendar) -> String {
        let day = calendar.dateComponents([.year, .month, .day], from: now)
        return String(format: "headroom-report-%04d-%02d-%02d.pdf", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }
}

#if os(Linux)
extension Report {
    /// The copy goes to the home directory under its own name, never into the working directory: run from inside
    /// the data directory, `.backup headroom.db` would write over the live database. The name carries the machine,
    /// so a home shared between machines doesn't get one machine's copy over another's. The target is quoted once
    /// for sqlite3's own argument parsing and, like the database path, once more for the shell.
    static func backupCommand(database: String, home: String, machine: String) -> String {
        let target = (home.hasSuffix("/") ? home : home + "/") + "headroom-copy-\(machine).db"
        let sqliteTarget =
            "\"" + target.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        return "sqlite3 \(shellQuoted(database)) \(shellQuoted(".backup " + sqliteTarget))"
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
