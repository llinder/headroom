import Foundation
import HeadroomCore

public struct UsageError: Error, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public enum Command: Equatable {
    case top
    case status
    case tag(String)
    case report(since: Date?, until: Date?, machine: String?, out: String?)
    case install(agents: Bool)
    case uninstall
    case statusline(format: String?, color: Bool, quiet: Bool)
    case agentHook(tool: String)
    case agentPretool(tool: String)
    case hookZsh
    case recordCommand(exe: String, seconds: Double)
    case leftovers(json: Bool, kept: Bool)
    case keep(name: String, forSeconds: Double?)
    case unkeep(name: String)
    case keeps
    case mcp
    case version
    case help
}

#if os(Linux)
let usageText = """
    usage: headroom [command]

      top                        live terminal view (default)
      status                     recorder health and coverage
      tag <text>                 mark the current moment
      report [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--machine ID] [--out FILE]
      install [--agents]         install the systemd user unit (and agent hooks)
      uninstall                  remove the systemd user unit
      leftovers [--json] [--kept] containers left running after their work ended
      keep <name> [--for 8h|7d]  stop flagging a leftover
      unkeep <name>              flag it again
      keeps                      list keep-list entries
      statusline [--format FMT] [--no-color] [--quiet]
      agent-hook <tool>          hook entry point for agent tools
      agent-hook pretool <tool>  pre-command advice hook for agent tools
      hook zsh                   print the zsh preexec/precmd snippet
      mcp                        read-only MCP server on stdio, for agents
      record-command <exe> <seconds>
      version
      help
    """
#else
let usageText = """
    usage: headroom [command]

      top                        live terminal view (default)
      status                     recorder health and coverage
      tag <text>                 mark the current moment
      report [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--machine ID] [--out FILE]
      install [--agents]         install the LaunchAgent (and agent hooks)
      uninstall                  remove the LaunchAgent
      leftovers [--json] [--kept] containers left running after their work ended
      keep <name> [--for 8h|7d]  stop flagging a leftover
      unkeep <name>              flag it again
      keeps                      list keep-list entries
      statusline [--format FMT] [--no-color] [--quiet]
      agent-hook <tool>          hook entry point for agent tools
      agent-hook pretool <tool>  pre-command advice hook for agent tools
      hook zsh                   print the zsh preexec/precmd snippet
      mcp                        read-only MCP server on stdio, for agents
      record-command <exe> <seconds>
      version
      help
    """
#endif

public func parse(_ args: [String]) throws(UsageError) -> Command {
    var rest = Array(args.dropFirst())
    guard !rest.isEmpty else { return .top }
    let name = rest.removeFirst()

    switch name {
    case "top":
        try expectNoArguments(rest, for: name)
        return .top
    case "status":
        try expectNoArguments(rest, for: name)
        return .status
    case "uninstall":
        try expectNoArguments(rest, for: name)
        return .uninstall
    case "mcp":
        try expectNoArguments(rest, for: name)
        return .mcp
    case "version", "--version":
        try expectNoArguments(rest, for: name)
        return .version
    case "help", "--help", "-h":
        return .help
    case "tag":
        // `--` ends flag parsing so tag text can start with dashes.
        if rest.first == "--" { rest.removeFirst() } else if let flag = rest.first(where: { $0.hasPrefix("--") }) {
            throw UsageError("unknown flag \(flag) for tag")
        }
        guard !rest.isEmpty else { throw UsageError("tag needs text") }
        return .tag(rest.joined(separator: " "))
    case "report":
        return try parseReport(rest)
    case "install":
        var agents = false
        for arg in rest {
            guard arg == "--agents" else { throw unknown(arg, for: name) }
            agents = true
        }
        return .install(agents: agents)
    case "statusline":
        return try parseStatusline(rest)
    case "leftovers":
        var json = false
        var kept = false
        for arg in rest {
            switch arg {
            case "--json": json = true
            case "--kept": kept = true
            default: throw unknown(arg, for: name)
            }
        }
        return .leftovers(json: json, kept: kept)
    case "keep":
        return try parseKeep(rest)
    case "unkeep":
        guard rest.count == 1, let target = rest.first, !target.hasPrefix("-") else {
            throw UsageError("unkeep needs exactly one name")
        }
        return .unkeep(name: target)
    case "keeps":
        try expectNoArguments(rest, for: name)
        return .keeps
    case "agent-hook":
        // A missing tool exits 0 silently, as an old binary does: hooks must never fail the agent.
        if rest.first == "pretool", rest.count <= 2 { return .agentPretool(tool: rest.count == 2 ? rest[1] : "") }
        guard rest.count == 1, let tool = rest.first, !tool.hasPrefix("--") else {
            throw UsageError("agent-hook needs exactly one tool name")
        }
        return .agentHook(tool: tool)
    case "hook":
        guard rest == ["zsh"] else { throw UsageError("hook supports only: zsh") }
        return .hookZsh
    case "record-command":
        guard rest.count == 2, let seconds = Double(rest[1]), seconds >= 0 else {
            throw UsageError("record-command needs <exe> <seconds>")
        }
        return .recordCommand(exe: rest[0], seconds: seconds)
    default:
        throw UsageError("unknown command \(name)")
    }
}

private func unknown(_ arg: String, for command: String) -> UsageError {
    arg.hasPrefix("-") ? UsageError("unknown flag \(arg) for \(command)") : UsageError("unexpected argument \(arg) for \(command)")
}

private func expectNoArguments(_ rest: [String], for command: String) throws(UsageError) {
    if let arg = rest.first { throw unknown(arg, for: command) }
}

private func parseReport(_ args: [String]) throws(UsageError) -> Command {
    var since: Date?
    var until: Date?
    var machine: String?
    var out: String?
    var index = 0
    while index < args.count {
        let flag = args[index]
        guard ["--since", "--until", "--machine", "--out"].contains(flag) else { throw unknown(flag, for: "report") }
        guard index + 1 < args.count else { throw UsageError("\(flag) needs a value") }
        let value = args[index + 1]
        switch flag {
        case "--since": since = try parseDay(value, flag: flag)
        case "--until": until = try parseDay(value, flag: flag)
        case "--machine": machine = value
        default: out = value
        }
        index += 2
    }
    return .report(since: since, until: until, machine: machine, out: out)
}

private func parseKeep(_ args: [String]) throws(UsageError) -> Command {
    var name: String?
    var seconds: Double?
    var index = 0
    while index < args.count {
        let arg = args[index]
        if arg == "--for" {
            guard index + 1 < args.count else { throw UsageError("--for needs a value") }
            guard case let .duration(value)? = Lifetime(label: args[index + 1]) else {
                throw UsageError("--for needs a duration such as 30m, 8h or 7d")
            }
            seconds = value
            index += 1
        } else if arg.hasPrefix("-") {
            throw unknown(arg, for: "keep")
        } else if name == nil {
            name = arg
        } else {
            throw unknown(arg, for: "keep")
        }
        index += 1
    }
    guard let name else { throw UsageError("keep needs a name") }
    return .keep(name: name, forSeconds: seconds)
}

private func parseStatusline(_ args: [String]) throws(UsageError) -> Command {
    var format: String?
    var color = true
    var quiet = false
    var index = 0
    while index < args.count {
        switch args[index] {
        case "--no-color":
            color = false
        case "--quiet":
            quiet = true
        case "--format":
            guard index + 1 < args.count else { throw UsageError("--format needs a value") }
            format = args[index + 1]
            index += 1
        default:
            throw unknown(args[index], for: "statusline")
        }
        index += 1
    }
    return .statusline(format: format, color: color, quiet: quiet)
}

private func parseDay(_ text: String, flag: String) throws(UsageError) -> Date {
    let calendar = Calendar.current
    let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
    guard parts.count == 3, let year = parts[0], let month = parts[1], let day = parts[2],
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day))
    else { throw UsageError("\(flag) needs a date as YYYY-MM-DD") }
    // `date(from:)` rolls 2026-02-30 over into March, so the round trip is what rejects it.
    let back = calendar.dateComponents([.year, .month, .day], from: date)
    guard back.year == year, back.month == month, back.day == day else {
        throw UsageError("\(flag) needs a real date as YYYY-MM-DD")
    }
    return date
}

public func run(_ args: [String]) -> Int32 {
    run(args, out: { print($0) }, err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
}

func run(_ args: [String], out: (String) -> Void, err: (String) -> Void) -> Int32 {
    let command: Command
    do {
        command = try parse(args)
    } catch {
        err("headroom: \(error.message)\n\(usageText)")
        return 2
    }

    switch command {
    case .status:
        return Status.run(paths: .standard(), now: Date())
    case let .tag(text):
        return Tag.run(text: text, paths: .standard(), now: Date(), out: out, err: err)
    case let .leftovers(json, kept):
        return Leftovers.run(paths: .standard(), now: Date(), json: json, kept: kept, out: out)
    case let .keep(name, forSeconds):
        return Leftovers.keep(name: name, forSeconds: forSeconds, paths: .standard(), now: Date(), out: out, err: err)
    case let .unkeep(name):
        return Leftovers.unkeep(name: name, paths: .standard(), out: out, err: err)
    case .keeps:
        return Leftovers.keeps(paths: .standard(), now: Date(), out: out, err: err)
    case .version:
        out("headroom \(HeadroomVersion.current)")
        return 0
    case .help:
        out(usageText)
        return 0
    case let .install(agents):
        guard let executable = Bundle.main.executableURL else {
            err("headroom: cannot locate the running executable")
            return 1
        }
        #if os(Linux)
        let units = SystemdUnit.placement(
            home: FileManager.default.homeDirectoryForCurrentUser, shellEnvironment: ProcessInfo.processInfo.environment,
            manager: Install.managerEnvironment)
        return Install.run(
            agents: agents, home: FileManager.default.homeDirectoryForCurrentUser,
            sourceDir: executable.resolvingSymlinksInPath().deletingLastPathComponent(),
            dataDirectory: Paths.standard().root, unit: units.unit, staleUnits: units.stale,
            user: Install.userName(uid: getuid()),
            lingerDirectory: URL(filePath: "/var/lib/systemd/linger", directoryHint: .isDirectory), now: Date(),
            systemctl: Install.systemctl, runner: Install.runProcess, find: Install.which, out: out, err: err)
        #else
        return Install.run(
            agents: agents, home: FileManager.default.homeDirectoryForCurrentUser,
            sourceDir: executable.resolvingSymlinksInPath().deletingLastPathComponent(), uid: getuid(), now: Date(),
            launchctl: Install.launchctl, runner: Install.runProcess, find: Install.which, out: out, err: err)
        #endif
    case .uninstall:
        #if os(Linux)
        let units = SystemdUnit.placement(
            home: FileManager.default.homeDirectoryForCurrentUser, shellEnvironment: ProcessInfo.processInfo.environment,
            manager: Install.managerEnvironment)
        return Install.uninstall(
            home: FileManager.default.homeDirectoryForCurrentUser, dataDirectory: Paths.standard().root,
            units: [units.unit] + units.stale, now: Date(), systemctl: Install.systemctl, runner: Install.runProcess,
            find: Install.which, out: out, err: err)
        #else
        return Install.uninstall(
            home: FileManager.default.homeDirectoryForCurrentUser, dataDirectory: Paths.standard().root, uid: getuid(),
            now: Date(), launchctl: Install.launchctl, runner: Install.runProcess, find: Install.which, out: out,
            err: err)
        #endif
    case let .statusline(format, color, quiet):
        out(StatusLine.render(template: format ?? StatusLineFormatter.defaultTemplate, color: color, quiet: quiet))
        return 0
    case let .agentHook(tool):
        return AgentHook.run(tool: tool)
    case let .agentPretool(tool):
        return AgentHook.runPretool(tool: tool)
    case .mcp:
        // A client that exits mid-reply must end the server through a failed write, not SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        MCPServer(paths: .standard(), now: { Date().timeIntervalSince1970 })
            .serve(input: .standardInput, output: .standardOutput)
        return 0
    case .hookZsh:
        out(ShellHook.zshSnippet)
        return 0
    case let .recordCommand(exe, seconds):
        return ShellHook.runRecordCommand(exe: exe, seconds: seconds)
    case .top:
        return TopCommand.run(paths: .standard(), out: out, err: err)
    case let .report(since, until, machine, file):
        return Report.run(
            since: since, until: until, machine: machine, file: file, paths: .standard(), now: Date(), out: out, err: err)
    }
}
