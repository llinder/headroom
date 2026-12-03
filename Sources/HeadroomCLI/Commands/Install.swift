import Foundation

#if os(macOS)
enum LaunchAgent {
    static let label = "io.github.llinder.headroom"

    // The recorder logs through os.Logger, so launchd's stdout/stderr files would only collect nothing.
    static func plist(binary: String) throws -> Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Background",
            "LowPriorityIO": true,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }
}
#endif

struct HookConfigError: Error, Equatable {
    let message: String
}

enum HookConfig {
    static let marker = "headroom agent-hook"
    private static let writing: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

    /// Headroom entries of the same mode (pretool or session) under an event are one entry: a moved binary rewrites
    /// the command in place and leftover duplicates collapse. An already-correct file comes back as the same bytes,
    /// so a reinstall never rewrites, re-sorts or backs it up.
    static func merged(_ json: Data?, event: String, matcher: String?, command: String) throws -> Data {
        var root = try parse(json)
        var hooks = try section(root["hooks"])
        var groups = try groupList(hooks[event], event: event)
        let pretool = isPretool(command)
        var found = false
        var changed = false
        var rebuilt: [[String: Any]] = []
        for group in groups {
            guard let entries = group["hooks"] as? [[String: Any]] else {
                rebuilt.append(group)
                continue
            }
            var kept: [[String: Any]] = []
            for var entry in entries {
                guard isOurs(entry), let existing = entry["command"] as? String, isPretool(existing) == pretool else {
                    kept.append(entry)
                    continue
                }
                if found {
                    changed = true
                    continue
                }
                found = true
                if existing != command {
                    entry["command"] = command
                    changed = true
                }
                kept.append(entry)
            }
            if kept.isEmpty { continue }
            var copy = group
            copy["hooks"] = kept
            rebuilt.append(copy)
        }
        if found {
            if let json, !changed { return json }
            groups = rebuilt
        } else {
            let entry: [String: Any] = ["type": "command", "command": command, "timeout": 5]
            var group: [String: Any] = ["hooks": [entry]]
            group["matcher"] = matcher
            groups.append(group)
        }
        hooks[event] = groups
        root["hooks"] = hooks
        return try encode(root)
    }

    static func removed(_ json: Data) throws -> Data {
        var root = try parse(json)
        var hooks = try section(root["hooks"])
        var touched = false
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            var eventTouched = false
            let kept = groups.compactMap { group -> [String: Any]? in
                guard let entries = group["hooks"] as? [[String: Any]] else { return group }
                let rest = entries.filter { !isOurs($0) }
                if rest.count == entries.count { return group }
                eventTouched = true
                if rest.isEmpty { return nil }
                var copy = group
                copy["hooks"] = rest
                return copy
            }
            guard eventTouched else { continue }
            touched = true
            hooks[event] = kept.isEmpty ? nil : kept
        }
        if touched { root["hooks"] = hooks.isEmpty ? nil : hooks }
        return try encode(root)
    }

    static func contains(_ json: Data, event: String) -> Bool {
        guard let root = try? parse(json), let hooks = root["hooks"] as? [String: Any],
            let groups = hooks[event] as? [[String: Any]]
        else { return false }
        return groups.contains { ($0["hooks"] as? [[String: Any]] ?? []).contains(where: isOurs) }
    }

    private static func isPretool(_ command: String) -> Bool { command.contains(" agent-hook pretool ") }

    private static func isOurs(_ entry: [String: Any]) -> Bool {
        (entry["command"] as? String)?.contains(marker) == true
    }

    private static func parse(_ json: Data?) throws -> [String: Any] {
        guard let json else { return [:] }
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
            throw HookConfigError(message: "not a JSON object")
        }
        return root
    }

    private static func section(_ value: Any?) throws -> [String: Any] {
        guard let value else { return [:] }
        guard let dict = value as? [String: Any] else { throw HookConfigError(message: "hooks is not an object") }
        return dict
    }

    private static func groupList(_ value: Any?, event: String) throws -> [[String: Any]] {
        guard let value else { return [] }
        guard let list = value as? [[String: Any]] else {
            throw HookConfigError(message: "hooks.\(event) is not a list of objects")
        }
        return list
    }

    private static func encode(_ root: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: root, options: writing)
    }
}

enum Install {
    private static let hookEvents = ["SessionStart", "PreToolUse"]
    private static let binaries = ["headroom", "headroomd"]
    #if os(macOS)
    private static let bootstrapAttempts = 5

    static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        // bootout of a job that isn't loaded is the normal first-install case, so its complaint is noise.
        if arguments.first == "bootout" { process.standardError = FileHandle.nullDevice }
        guard (try? process.run()) != nil else { return 127 }
        process.waitUntilExit()
        return process.terminationStatus
    }
    #endif

    private static func hookFiles(home: URL) -> [(url: URL, tool: String)] {
        [(home.appending(path: ".claude/settings.json"), "claude"), (home.appending(path: ".codex/hooks.json"), "codex")]
    }

    #if os(macOS)
    private static func plistURL(home: URL) -> URL {
        home.appending(path: "Library/LaunchAgents/\(LaunchAgent.label).plist")
    }
    #endif

    typealias Runner = ([String]) -> (status: Int32, stdout: String)

    /// Runs a CLI with no stdin and returns its stdout. Its stderr is dropped: `mcp remove` of a server that isn't
    /// registered complains there, and that is the expected case.
    static func runProcess(_ arguments: [String]) -> (status: Int32, stdout: String) {
        guard let executable = arguments.first else { return (127, "") }
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = Array(arguments.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (127, "") }
        // Draining before the wait keeps a chatty child from blocking on a full pipe.
        let output = (try? pipe.fileHandleForReading.readToEnd()) ?? nil
        process.waitUntilExit()
        return (process.terminationStatus, output.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    static func which(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in path.split(separator: ":") where !dir.isEmpty {
            let candidate = URL(filePath: String(dir)).appending(path: name).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static let mcpName = "headroom"

    private static func mcpAdd(tool: String, cli: String, exe: String) -> [String] {
        tool == "claude"
            ? [cli, "mcp", "add", "--scope", "user", mcpName, "--", exe, "mcp"]
            : [cli, "mcp", "add", mcpName, "--", exe, "mcp"]
    }

    private static func mcpRemove(tool: String, cli: String) -> [String] {
        tool == "claude" ? [cli, "mcp", "remove", "--scope", "user", mcpName] : [cli, "mcp", "remove", mcpName]
    }

    /// Both CLIs print one server per line with its name first: Claude Code as `name: command - status`, Codex as a
    /// table row. Matching the whole first field keeps `headroom-dev`, or a path containing `headroom`, from counting.
    static func mcpRegistered(_ listing: String) -> Bool {
        listing.split(whereSeparator: \.isNewline).contains { line in
            guard let first = line.split(whereSeparator: \.isWhitespace).first else { return false }
            return first == mcpName || first == "\(mcpName):"
        }
    }

    static func mcpRegister(
        exe: String, runner: Runner, find: (String) -> String?, out: (String) -> Void, err: (String) -> Void
    ) {
        let found = ["claude", "codex"].compactMap { tool in find(tool).map { (tool: tool, cli: $0) } }
        // `claude mcp list` health-checks every configured server and can take half a minute.
        if !found.isEmpty { out("checking MCP registrations…") }
        for (tool, cli) in found {
            let listing = runner([cli, "mcp", "list"])
            if listing.status == 0, mcpRegistered(listing.stdout) {
                out("\(tool): headroom MCP server already registered")
                continue
            }
            let add = mcpAdd(tool: tool, cli: cli, exe: exe)
            let status = runner(add).status
            if status == 0 {
                out("\(tool): registered the headroom MCP server")
            } else {
                err("\(tool) mcp add failed with status \(status); to register by hand: \(add.joined(separator: " "))")
            }
        }
    }

    #if os(macOS)
    static func run(
        agents: Bool, home: URL, sourceDir: URL, uid: UInt32, now: Date, launchctl: ([String]) -> Int32,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }, runner: Runner,
        find: (String) -> String?, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        let fm = FileManager.default
        let bin = home.appending(path: ".local/bin")
        do {
            for name in binaries where !fm.isReadableFile(atPath: sourceDir.appending(path: name).path) {
                err("install failed: \(sourceDir.appending(path: name).path) not found")
                return 1
            }
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            for name in binaries {
                try replace(bin.appending(path: name), withCopyOf: sourceDir.appending(path: name))
            }
            let plist = plistURL(home: home)
            try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LaunchAgent.plist(binary: bin.appending(path: "headroomd").path).write(to: plist, options: .atomic)

            _ = launchctl(["bootout", "gui/\(uid)/\(LaunchAgent.label)"])
            // Bootstrapping right after bootout of a live job often fails with I/O error 5 until launchd finishes teardown.
            var status = launchctl(["bootstrap", "gui/\(uid)", plist.path])
            for _ in 1..<bootstrapAttempts where status != 0 {
                sleep(0.2)
                status = launchctl(["bootstrap", "gui/\(uid)", plist.path])
            }
            guard status == 0 else {
                err("launchctl bootstrap failed with status \(status)")
                return 1
            }
        } catch {
            err("install failed: \(error.localizedDescription)")
            return 1
        }
        out("installed \(bin.path) and started \(LaunchAgent.label)")

        guard agents else { return 0 }
        let exe = bin.appending(path: "headroom").path
        for (file, tool) in hookFiles(home: home) where fm.fileExists(atPath: file.deletingLastPathComponent().path) {
            let written = update(file, now: now, out: out, err: err) {
                let session = try HookConfig.merged(
                    $0, event: "SessionStart", matcher: nil, command: "\(exe) agent-hook \(tool)")
                return try HookConfig.merged(
                    session, event: "PreToolUse", matcher: "Bash", command: "\(exe) agent-hook pretool \(tool)")
            }
            if tool == "codex", written { out("codex: approve the new headroom hooks when Codex asks you to trust them") }
        }
        mcpRegister(exe: exe, runner: runner, find: find, out: out, err: err)
        out(
            """
            status line: ccstatusline custom command: \(exe) statusline
            or Claude Code: "statusLine": {"type":"command","command":"\(exe) statusline"}
            """)
        return 0
    }

    static func uninstall(
        home: URL, dataDirectory: URL, uid: UInt32, now: Date, launchctl: ([String]) -> Int32, runner: Runner,
        find: (String) -> String?, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        let fm = FileManager.default
        _ = launchctl(["bootout", "gui/\(uid)/\(LaunchAgent.label)"])
        let targets = [plistURL(home: home)] + binaries.map { home.appending(path: ".local/bin/\($0)") }
        for target in targets where fm.fileExists(atPath: target.path) {
            do {
                try fm.removeItem(at: target)
            } catch {
                err("could not remove \(target.path): \(error.localizedDescription)")
            }
        }
        for (file, _) in hookFiles(home: home) where fm.fileExists(atPath: file.path) {
            update(file, now: now, out: out, err: err) { data in
                guard let data, hookEvents.contains(where: { HookConfig.contains(data, event: $0) }) else { return nil }
                return try HookConfig.removed(data)
            }
        }
        // Failures are ignored: the usual one is that headroom was never registered with that CLI.
        for tool in ["claude", "codex"] {
            guard let cli = find(tool) else { continue }
            _ = runner(mcpRemove(tool: tool, cli: cli))
        }
        out("uninstalled \(LaunchAgent.label)")
        out("data kept at \(dataDirectory.path)")
        return 0
    }
    #endif

    /// Backs up the original and writes only when the content changes. Only a missing file counts as empty: an
    /// unreadable or unparseable one is reported and left alone. Symlinks are resolved so the link survives the write.
    @discardableResult
    private static func update(
        _ original: URL, now: Date, out: (String) -> Void, err: (String) -> Void, transform: (Data?) throws -> Data?
    ) -> Bool {
        let file = original.resolvingSymlinksInPath()
        let fm = FileManager.default
        var existing: Data?
        if fm.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file) else {
                err("\(original.path): unreadable, left unchanged")
                return false
            }
            existing = data
        }
        do {
            guard let updated = try transform(existing) else { return false }
            if let existing {
                if updated == existing { return false }
                let old = try JSONSerialization.jsonObject(with: existing) as? NSDictionary
                let new = try JSONSerialization.jsonObject(with: updated) as? NSDictionary
                if old == new { return false }
                try backup(file, contents: existing, now: now)
            }
            // Atomic writes land a new inode at the default mode; configs here can hold tokens, so keep the original's.
            let mode = existing == nil ? 0o600 : try permissions(of: file)
            try updated.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
            out("updated \(original.path)")
            return true
        } catch let error as HookConfigError {
            err("\(original.path): \(error.message); left unchanged")
            return false
        } catch {
            err("\(original.path): \(error.localizedDescription); left unchanged")
            return false
        }
    }

    private static func permissions(of file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
    }

    // O_EXCL makes the name claim atomic, so concurrent installs can't clobber each other's backup.
    private static func backup(_ file: URL, contents: Data, now: Date) throws {
        let mode = try permissions(of: file)
        let base = file.deletingLastPathComponent().appending(
            path: "\(file.lastPathComponent).headroom-backup-\(Int(now.timeIntervalSince1970))")
        var suffix = 0
        while true {
            let target = suffix == 0 ? base : URL(filePath: "\(base.path)-\(suffix)")
            let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(mode))
            if fd < 0 {
                guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                suffix += 1
                continue
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: contents)
            try handle.close()
            return
        }
    }

    // rename(2) swaps the file atomically, so a running recorder never sees a half-written binary.
    private static func replace(_ destination: URL, withCopyOf source: URL) throws {
        let temp = destination.deletingLastPathComponent().appending(
            path: ".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: source, to: temp)
            guard rename(temp.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}

#if os(Linux)
/// The systemd user unit that runs the recorder, the counterpart of the macOS LaunchAgent.
enum SystemdUnit {
    static let name = "headroomd.service"

    /// Restart=always with a 10 s delay matches launchd's KeepAlive and its restart throttle; Nice and the idle I/O
    /// class stand in for ProcessType Background and LowPriorityIO. The journal collects the recorder's log.
    /// Type=exec (systemd 240 and later) makes `restart` fail when the binary can't be executed, where the default
    /// Type=simple reports success as soon as it forks.
    ///
    /// The user manager doesn't read shell profiles, so an `XDG_DATA_HOME` or `HEADROOM_ROOT` set there would
    /// never reach the recorder, which would then write where the CLI, status line and hooks don't look. The data
    /// directory the installing shell resolved is pinned in the unit instead.
    static func contents(binary: String, dataDirectory: String) -> String {
        """
        [Unit]
        Description=headroom recorder
        Documentation=https://github.com/llinder/headroom

        [Service]
        Type=exec
        ExecStart=\(quoted(binary))
        Environment=\(quoted("HEADROOM_ROOT=" + dataDirectory))
        Restart=always
        RestartSec=10
        Nice=10
        IOSchedulingClass=idle

        [Install]
        WantedBy=default.target

        """
    }

    /// A unit file treats `%` as a specifier and splits ExecStart and Environment on spaces, so the value is
    /// escaped and quoted.
    static func quoted(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
        return "\"\(escaped)\""
    }

    static func url(configHome: URL) -> URL {
        configHome.appending(path: "systemd/user/\(name)")
    }

    /// Where `install` puts the unit, as far as the user manager could be asked.
    enum Choice: Equatable {
        /// The manager reads units from this file's directory.
        case listed(URL)
        /// No manager answered, so this is systemd's default, `~/.config/systemd/user`, unchecked.
        case unconfirmed(URL)
        /// The manager answered, but its unit search path, printed here as it gave it, has none of the candidates.
        case unlisted(unitPath: String)
    }

    struct Placement: Equatable {
        let choice: Choice
        /// Every place a unit of ours may be, in the order they are tried: `~/.config`, the shell's and
        /// `show-environment`'s `XDG_CONFIG_HOME`, then the config home `UnitPath` starts with.
        let candidates: [URL]

        /// The copies `install` removes: every candidate but the unit's own. With no answer from the manager there
        /// are none, because the shell's `XDG_CONFIG_HOME` may be the manager's too (pam_env) and hold the live unit.
        var stale: [URL] {
            guard case let .listed(unit) = choice else { return [] }
            return candidates.filter { $0.path != unit.path }
        }
    }

    /// The user manager reads units from the directories in its `UnitPath`. The user config directory there comes
    /// from `XDG_CONFIG_HOME` in the manager's own process environment, which no command prints:
    /// `show-environment` also lists what `environment.d`, `set-environment` and `import-environment` added, and
    /// none of that reaches the search path. So each candidate, `~/.config` first, then the shell's and
    /// `show-environment`'s `XDG_CONFIG_HOME`, then the config home `UnitPath` starts with, is looked up in
    /// `UnitPath`, and the first one there is the unit's place. `systemctl` runs `systemctl --user` with the given
    /// arguments.
    static func placement(home: URL, shellEnvironment: [String: String], systemctl: Install.Runner) -> Placement {
        let environment = systemctl(["show-environment"])
        let managerConfig = environment.status == 0 ? environmentValue("XDG_CONFIG_HOME", in: environment.stdout) : nil
        // Not `--value`, which systemd before 230 rejects: the query would fail there and pass for no manager.
        let query = systemctl(["show", "-p", "UnitPath"])
        let line = query.stdout.split(separator: "\n").first { $0.hasPrefix("UnitPath=") }
        let unitPath =
            query.status == 0 ? line.map { $0.dropFirst("UnitPath=".count).trimmingCharacters(in: .whitespaces) } ?? "" : ""
        var candidates: [URL] = []
        for configHome in [
            home.appending(path: ".config", directoryHint: .isDirectory),
            absoluteDirectory(shellEnvironment["XDG_CONFIG_HOME"]), absoluteDirectory(managerConfig),
            configHome(leading: unitPath),
        ].compactMap({ $0 }) {
            let unit = url(configHome: configHome).standardizedFileURL
            if !candidates.contains(where: { $0.path == unit.path }) { candidates.append(unit) }
        }
        guard !unitPath.isEmpty else {
            return Placement(choice: .unconfirmed(candidates[0]), candidates: candidates)
        }
        guard let unit = candidates.first(where: { isListed($0.deletingLastPathComponent(), in: unitPath) }) else {
            return Placement(choice: .unlisted(unitPath: unitPath), candidates: candidates)
        }
        return Placement(choice: .listed(unit), candidates: candidates)
    }

    /// The manager's own config home: systemd starts a user manager's search path with
    /// `<config home>/systemd/user.control`, unless `SYSTEMD_UNIT_PATH` replaced or led it. An `environment.d` file
    /// can make `show-environment`, and a session that imports it, name another one.
    private static func configHome(leading unitPath: String) -> URL? {
        let control = "/systemd/user.control"
        guard let first = unitPathEntries(unitPath).first, first.hasSuffix(control) else { return nil }
        return absoluteDirectory(String(first.dropLast(control.count)))
    }

    /// A directory is matched as a whole entry of `UnitPath`. A symlink on either side (`~/.config` linked into a
    /// dotfiles directory, `/home` linked to `/var/home`) is resolved before entries are compared.
    static func isListed(_ directory: URL, in unitPath: String) -> Bool {
        let path = directory.standardizedFileURL.path
        let entries = unitPathEntries(unitPath)
        if entries.contains(path) { return true }
        // A version that prints entries raw leaves a space in a name indistinguishable from a separator.
        if !unitPath.contains("\""), (" " + unitPath + " ").contains(" " + path + " ") { return true }
        let resolved = resolvedPath(path)
        return entries.contains { resolvedPath($0) == resolved }
    }

    /// `UnitPath` as `systemctl show` prints it: entries separated by spaces. systemd 255 double-quotes an entry
    /// holding a space or a shell-special character (`/home/o'neil`), and backslash-escapes `"`, `\`, `` ` `` and `$`
    /// inside the quotes. Any other escape there stands for a control character or invalid UTF-8, which no home or
    /// `XDG_CONFIG_HOME` the candidates come from would hold, so that entry is dropped.
    static func unitPathEntries(_ unitPath: String) -> [String] {
        var entries: [String] = []
        var scalars = unitPath.unicodeScalars.makeIterator()
        while let first = scalars.next() {
            guard first != " " else { continue }
            var entry = String.UnicodeScalarView()
            guard first == "\"" else {
                entry.append(first)
                while let c = scalars.next(), c != " " { entry.append(c) }
                entries.append(String(entry))
                continue
            }
            var readable = true
            var closed = false
            while let c = scalars.next() {
                if c == "\"" {
                    closed = true
                    break
                }
                guard c == "\\" else {
                    entry.append(c)
                    continue
                }
                guard let escaped = scalars.next() else { break }
                if "\"\\`$".unicodeScalars.contains(escaped) { entry.append(escaped) } else { readable = false }
            }
            if readable, closed { entries.append(String(entry)) }
        }
        return entries
    }

    /// The path with every symlink in it resolved, as far as it exists; a missing tail is kept as written.
    static func resolvedPath(_ path: String) -> String {
        var existing = URL(filePath: path).standardizedFileURL
        var missing: [String] = []
        while existing.path != "/" {
            if let real = realpath(existing.path, nil) {
                defer { free(real) }
                return missing.reversed().reduce(URL(filePath: String(cString: real))) { $0.appending(path: $1) }.path
            }
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        return path
    }

    /// The XDG spec says to ignore a relative value.
    private static func absoluteDirectory(_ path: String?) -> URL? {
        guard let path, path.hasPrefix("/") else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    /// One variable from `show-environment` output. Newer systemd versions quote a value that has spaces or other
    /// shell-special characters as `$'…'` with backslash escapes; older ones print it raw. An escape a directory
    /// name has no business holding (a control character) makes the value unreadable, and the caller falls back.
    static func environmentValue(_ name: String, in output: String) -> String? {
        let prefix = name + "="
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else { return nil }
        let value = line.dropFirst(prefix.count)
        guard value.hasPrefix("$'"), value.hasSuffix("'"), value.count >= 3 else { return String(value) }
        var result = ""
        var chars = value.dropFirst(2).dropLast().makeIterator()
        while let c = chars.next() {
            guard c == "\\" else {
                result.append(c)
                continue
            }
            guard let escaped = chars.next(), escaped == "\\" || escaped == "'" || escaped == "\"" else { return nil }
            result.append(escaped)
        }
        return result
    }
}

extension Install {
    /// Runs `systemctl --user` with the given arguments. Its stderr is kept, except for `disable`, where a unit
    /// that was never installed is the expected case.
    static func systemctl(_ arguments: [String]) -> Int32 {
        guard let executable = which("systemctl") else { return 127 }
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = ["--user"] + arguments
        if arguments.first == "disable" { process.standardError = FileHandle.nullDevice }
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return 127 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Runs `systemctl --user` with the given arguments and returns its stdout, for queries.
    static func systemctlOutput(_ arguments: [String]) -> (status: Int32, stdout: String) {
        guard let executable = which("systemctl") else { return (127, "") }
        return runProcess([executable, "--user"] + arguments)
    }

    /// Removes a unit file and the `enable` link to it next to it, which would dangle once the unit is gone.
    private static func removeUnit(_ unit: URL, err: (String) -> Void) {
        let fm = FileManager.default
        let wants = unit.deletingLastPathComponent().appending(path: "default.target.wants/\(SystemdUnit.name)")
        for target in [wants, unit] where (try? fm.attributesOfItem(atPath: target.path)) != nil {
            do {
                try fm.removeItem(at: target)
            } catch {
                err("could not remove \(target.path): \(error.localizedDescription)")
            }
        }
    }

    /// The login name for the linger hint, which is what `loginctl enable-linger` takes.
    static func userName(uid: UInt32) -> String {
        guard let entry = getpwuid(uid), let name = entry.pointee.pw_name else { return String(uid) }
        return String(cString: name)
    }

    private static func lingerHint(user: String) -> String {
        "`loginctl enable-linger \(user)` starts it at boot and keeps it running after you log out (it may need sudo)"
    }

    /// Without linger the user manager, and the recorder with it, stops when the last session ends: on a server
    /// reached over ssh that is the end of every session.
    static func run(
        agents: Bool, home: URL, sourceDir: URL, dataDirectory: URL, placement: SystemdUnit.Placement, user: String,
        lingerDirectory: URL, now: Date, systemctl: ([String]) -> Int32, runner: Runner, find: (String) -> String?, out: (String) -> Void,
        err: (String) -> Void
    ) -> Int32 {
        let unit: URL
        let confirmed: Bool
        switch placement.choice {
        case let .listed(listed): (unit, confirmed) = (listed, true)
        case let .unconfirmed(fallback): (unit, confirmed) = (fallback, false)
        case let .unlisted(unitPath):
            let directories = placement.candidates.map { $0.deletingLastPathComponent().path }
            err(
                """
                install failed: the systemd user manager reads units from none of \
                \(directories.joined(separator: ", ")), so nothing was installed. Its unit search path is: \(unitPath)
                (one cause is SYSTEMD_UNIT_PATH set for the manager, which replaces the usual search path)
                """)
            return 1
        }
        let fm = FileManager.default
        let bin = home.appending(path: ".local/bin")
        do {
            for name in binaries where !fm.isReadableFile(atPath: sourceDir.appending(path: name).path) {
                err("install failed: \(sourceDir.appending(path: name).path) not found")
                return 1
            }
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            for name in binaries {
                try replace(bin.appending(path: name), withCopyOf: sourceDir.appending(path: name))
            }
            try fm.createDirectory(at: unit.deletingLastPathComponent(), withIntermediateDirectories: true)
            let contents = SystemdUnit.contents(
                binary: bin.appending(path: "headroomd").path, dataDirectory: dataDirectory.path)
            try Data(contents.utf8).write(to: unit, options: .atomic)
        } catch {
            err("install failed: \(error.localizedDescription)")
            return 1
        }
        // An earlier install may have written the unit where the manager doesn't look. Left there, it outlives
        // every later install and uninstall. A candidate that is the new unit under another name (a symlinked
        // directory) stays.
        let unitFile = SystemdUnit.resolvedPath(unit.path)
        for stale in placement.stale where SystemdUnit.resolvedPath(stale.path) != unitFile {
            removeUnit(stale, err: err)
        }

        let reload = systemctl(["daemon-reload"])
        guard reload == 0 else {
            // A confirmed place means the manager answered the UnitPath query a moment ago.
            err(
                confirmed
                    ? """
                    headroom: systemctl --user daemon-reload failed with status \(reload), so the recorder isn't \
                    running. The unit is at \(unit.path); once a reload works, run: systemctl --user enable --now \
                    \(SystemdUnit.name)
                    """
                    : """
                    headroom: no systemd user manager answered (systemctl --user daemon-reload exited \(reload)), so \
                    the recorder isn't running. The unit was written to \(unit.path), but with no manager to ask, its \
                    location couldn't be confirmed, and no other copy of it was removed.
                    \(lingerHint(user: user)); then, where `systemctl --user status` works, run \
                    `\(bin.appending(path: "headroom").path) install` again to put the unit where the manager reads it.
                    """)
            return 1
        }
        if !confirmed {
            err(
                """
                headroom: the user manager's unit search path couldn't be read (systemctl --user show -p UnitPath \
                failed), so the unit was written to systemd's default, \(unit.path), unchecked, and no other copy of \
                it was removed
                """)
        }
        // restart, not start: a reinstall must pick up the new binary.
        for command in [["enable", SystemdUnit.name], ["restart", SystemdUnit.name]] {
            let status = systemctl(command)
            guard status == 0 else {
                err("systemctl --user \(command.joined(separator: " ")) failed with status \(status)")
                return 1
            }
        }
        out("installed \(bin.path) and started \(SystemdUnit.name)")
        if !fm.fileExists(atPath: lingerDirectory.appending(path: user).path) {
            out("linger is off, so the recorder stops when your last session ends; \(lingerHint(user: user))")
        }

        guard agents else { return 0 }
        let exe = bin.appending(path: "headroom").path
        for (file, tool) in hookFiles(home: home) where fm.fileExists(atPath: file.deletingLastPathComponent().path) {
            let written = update(file, now: now, out: out, err: err) {
                let session = try HookConfig.merged(
                    $0, event: "SessionStart", matcher: nil, command: "\(exe) agent-hook \(tool)")
                return try HookConfig.merged(
                    session, event: "PreToolUse", matcher: "Bash", command: "\(exe) agent-hook pretool \(tool)")
            }
            if tool == "codex", written { out("codex: approve the new headroom hooks when Codex asks you to trust them") }
        }
        mcpRegister(exe: exe, runner: runner, find: find, out: out, err: err)
        out(
            """
            status line: ccstatusline custom command: \(exe) statusline
            or Claude Code: "statusLine": {"type":"command","command":"\(exe) statusline"}
            """)
        return 0
    }

    static func uninstall(
        home: URL, dataDirectory: URL, units: [URL], now: Date, systemctl: ([String]) -> Int32, runner: Runner,
        find: (String) -> String?, out: (String) -> Void, err: (String) -> Void
    ) -> Int32 {
        let fm = FileManager.default
        _ = systemctl(["disable", "--now", SystemdUnit.name])
        for unit in units { removeUnit(unit, err: err) }
        for target in binaries.map({ home.appending(path: ".local/bin/\($0)") }) where fm.fileExists(atPath: target.path) {
            do {
                try fm.removeItem(at: target)
            } catch {
                err("could not remove \(target.path): \(error.localizedDescription)")
            }
        }
        _ = systemctl(["daemon-reload"])
        for (file, _) in hookFiles(home: home) where fm.fileExists(atPath: file.path) {
            update(file, now: now, out: out, err: err) { data in
                guard let data, hookEvents.contains(where: { HookConfig.contains(data, event: $0) }) else { return nil }
                return try HookConfig.removed(data)
            }
        }
        // Failures are ignored: the usual one is that headroom was never registered with that CLI.
        for tool in ["claude", "codex"] {
            guard let cli = find(tool) else { continue }
            _ = runner(mcpRemove(tool: tool, cli: cli))
        }
        out("uninstalled \(SystemdUnit.name)")
        out("data kept at \(dataDirectory.path)")
        return 0
    }
}
#endif
