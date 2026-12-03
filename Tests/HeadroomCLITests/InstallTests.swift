import Foundation
import Testing

@testable import HeadroomCLI
@testable import HeadroomCore

private let ours = "/Users/x/.local/bin/headroom agent-hook claude"

private let existing = """
    {"statusLine":{"type":"command","command":"bash sl.sh"},"permissions":{"allow":["Bash"]},
     "hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"bash herdr-agent-state.sh session"}]}]}}
    """

private func object(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func commands(_ data: Data, event: String = "SessionStart") throws -> [String] {
    let hooks = try #require(try object(data)["hooks"] as? [String: Any])
    let groups = try #require(hooks[event] as? [[String: Any]])
    return groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
}

@Suite struct HookConfigTests {
    #if os(macOS)
    @Test func plistKeys() throws {
        let data = try LaunchAgent.plist(binary: "/opt/headroomd")
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "io.github.llinder.headroom")
        #expect(plist["ProgramArguments"] as? [String] == ["/opt/headroomd"])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["KeepAlive"] as? Bool == true)
        #expect(plist["ProcessType"] as? String == "Background")
        #expect(plist["LowPriorityIO"] as? Bool == true)
        #expect(plist["StandardOutPath"] as? String == "/dev/null")
        #expect(plist["StandardErrorPath"] as? String == "/dev/null")
    }
    #endif

    @Test func mergePreservesExisting() throws {
        let out = try HookConfig.merged(Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours)
        let root = try object(out)
        #expect(root["statusLine"] != nil)
        #expect(root["permissions"] != nil)
        #expect(try commands(out) == ["bash herdr-agent-state.sh session", ours])
    }

    @Test func mergeIdempotent() throws {
        let once = try HookConfig.merged(Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours)
        let twice = try HookConfig.merged(once, event: "SessionStart", matcher: nil, command: ours)
        #expect(try commands(twice).filter { $0.contains("headroom agent-hook") }.count == 1)
        #expect(once == twice)
        #expect(HookConfig.contains(twice, event: "SessionStart"))
    }

    @Test func mergeWithMarkerReturnsTheOriginalBytes() throws {
        let installed = Data(
            #"{ "zeta": 1, "hooks": {"SessionStart": [{"hooks": [{"command": "\#(ours)", "type": "command"}]}]}, "alpha": "a/b" }"#
                .utf8)
        #expect(try HookConfig.merged(installed, event: "SessionStart", matcher: nil, command: ours) == installed)
    }

    @Test func removeOnlyOurs() throws {
        let merged = try HookConfig.merged(Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours)
        let out = try HookConfig.removed(merged)
        #expect(try commands(out) == ["bash herdr-agent-state.sh session"])
        #expect(!HookConfig.contains(out, event: "SessionStart"))
    }

    @Test func removeDropsEmptiedKeys() throws {
        let merged = try HookConfig.merged(Data(#"{"model":"m"}"#.utf8), event: "SessionStart", matcher: nil, command: ours)
        let out = try object(try HookConfig.removed(merged))
        #expect(out["hooks"] == nil)
        #expect(out["model"] as? String == "m")
    }

    @Test func nilInputCreates() throws {
        let out = try HookConfig.merged(nil, event: "SessionStart", matcher: nil, command: ours)
        let hooks = try #require(try object(out)["hooks"] as? [String: Any])
        let group = try #require((hooks["SessionStart"] as? [[String: Any]])?.first)
        let entry = try #require((group["hooks"] as? [[String: Any]])?.first)
        #expect(entry["type"] as? String == "command")
        #expect(entry["command"] as? String == ours)
        #expect(entry["timeout"] as? Int == 5)
    }

    @Test func upgradeFromPhase1AddsPreToolUse() throws {
        let phase1 = try HookConfig.merged(Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours)
        let pre = "/Users/x/.local/bin/headroom agent-hook pretool claude"
        let out = try HookConfig.merged(phase1, event: "PreToolUse", matcher: "Bash", command: pre)
        #expect(try commands(out) == ["bash herdr-agent-state.sh session", ours])
        #expect(try commands(out, event: "PreToolUse") == [pre])
        let hooks = try #require(try object(out)["hooks"] as? [String: Any])
        let group = try #require((hooks["PreToolUse"] as? [[String: Any]])?.first)
        #expect(group["matcher"] as? String == "Bash")
        #expect(HookConfig.contains(out, event: "PreToolUse"))
    }

    @Test func mergeIsIdempotentPerEvent() throws {
        let pre = "/Users/x/.local/bin/headroom agent-hook pretool claude"
        let once = try HookConfig.merged(Data(existing.utf8), event: "PreToolUse", matcher: "Bash", command: pre)
        let twice = try HookConfig.merged(once, event: "PreToolUse", matcher: "Bash", command: pre)
        #expect(once == twice)
    }

    @Test func removeDropsAllOurEventsKeepsOthers() throws {
        let foreign = Data(
            #"{"hooks":{"PreToolUse":[{"matcher":"Edit","hooks":[{"type":"command","command":"other.sh"}]}]}}"#.utf8)
        let pre = "/Users/x/.local/bin/headroom agent-hook pretool claude"
        let a = try HookConfig.merged(foreign, event: "SessionStart", matcher: nil, command: ours)
        let b = try HookConfig.merged(a, event: "PreToolUse", matcher: "Bash", command: pre)
        let out = try HookConfig.removed(b)
        #expect(try commands(out, event: "PreToolUse") == ["other.sh"])
        let hooks = try #require(try object(out)["hooks"] as? [String: Any])
        #expect(hooks["SessionStart"] == nil)
        #expect(!HookConfig.contains(out, event: "PreToolUse"))
    }

    @Test func pathChangeReplacesInPlace() throws {
        let old = "/old/headroom agent-hook pretool claude"
        let moved = "/new/headroom agent-hook pretool claude"
        let first = try HookConfig.merged(Data(existing.utf8), event: "PreToolUse", matcher: "Bash", command: old)
        let out = try HookConfig.merged(first, event: "PreToolUse", matcher: "Bash", command: moved)
        #expect(try commands(out, event: "PreToolUse") == [moved])
        let hooks = try #require(try object(out)["hooks"] as? [String: Any])
        let group = try #require((hooks["PreToolUse"] as? [[String: Any]])?.first)
        #expect(group["matcher"] as? String == "Bash")
    }

    @Test func duplicateSameModeEntriesCollapse() throws {
        let dupes = Data(
            #"""
            {"hooks":{"SessionStart":[
            {"hooks":[{"type":"command","command":"/a/headroom agent-hook claude"}]},
            {"hooks":[{"type":"command","command":"keep.sh"},{"type":"command","command":"/b/headroom agent-hook claude"}]}]}}
            """#.utf8)
        let out = try HookConfig.merged(dupes, event: "SessionStart", matcher: nil, command: ours)
        #expect(try commands(out) == [ours, "keep.sh"])
    }

    @Test func foreignHookSharingGroupSurvivesRemove() throws {
        let shared = Data(
            #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"command":"other.sh"},{"command":"/a/headroom agent-hook pretool claude"}]}]}}"#
                .utf8)
        let out = try HookConfig.removed(shared)
        #expect(try commands(out, event: "PreToolUse") == ["other.sh"])
    }

    @Test func sessionStartHasNoMatcherKey() throws {
        let out = try HookConfig.merged(nil, event: "SessionStart", matcher: nil, command: ours)
        let hooks = try #require(try object(out)["hooks"] as? [String: Any])
        let group = try #require((hooks["SessionStart"] as? [[String: Any]])?.first)
        #expect(group["matcher"] == nil)
    }

    @Test func foreignEmptyEventListSurvivesRemove() throws {
        let src = Data(#"{"hooks":{"Stop":[],"SessionStart":[{"hooks":[{"command":"/a/headroom agent-hook claude"}]}]}}"#.utf8)
        let hooks = try #require(try object(try HookConfig.removed(src))["hooks"] as? [String: Any])
        #expect((hooks["Stop"] as? [Any])?.isEmpty == true)
        #expect(hooks["SessionStart"] == nil)
    }

    @Test func neverTouchesStatusLine() throws {
        let before = try #require(try object(Data(existing.utf8))["statusLine"])
        let after = try #require(try object(try HookConfig.merged(Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours))["statusLine"])
        let opts: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed]
        #expect(
            try JSONSerialization.data(withJSONObject: before, options: opts)
                == JSONSerialization.data(withJSONObject: after, options: opts))
    }

    @Test func changedHookFileIsWrittenSortedAndACorrectOneIsLeftAsIs() throws {
        let changed = String(decoding: try HookConfig.merged(
            Data(existing.utf8), event: "SessionStart", matcher: nil, command: ours), as: UTF8.self)
        let order = ["\"hooks\"", "\"permissions\"", "\"statusLine\""].compactMap { changed.range(of: $0)?.lowerBound }
        #expect(order.count == 3 && order == order.sorted(), "keys are written sorted")

        let unsorted = #"{"z":1,"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"\#(ours)","timeout":5}]}]},"a":2}"#
        let again = try HookConfig.merged(Data(unsorted.utf8), event: "SessionStart", matcher: nil, command: ours)
        #expect(again == Data(unsorted.utf8), "an already-correct file comes back byte for byte")
    }

    @Test func nonObjectIsRejected() {
        #expect(throws: HookConfigError.self) { try HookConfig.merged(Data("[1]".utf8), event: "SessionStart", matcher: nil, command: ours) }
        #expect(throws: HookConfigError.self) { try HookConfig.merged(Data("nope".utf8), event: "SessionStart", matcher: nil, command: ours) }
    }
}

private final class Home {
    let dir = FileManager.default.temporaryDirectory.appending(path: "headroom-install-\(UUID().uuidString)")
    var home: URL { dir.appending(path: "home") }
    var source: URL { dir.appending(path: "src") }
    var launchctlCalls: [[String]] = []

    init() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["headroom", "headroomd"] {
            try Data("bin-\(name)".utf8).write(to: source.appending(path: name))
        }
        try FileManager.default.createDirectory(at: home.appending(path: ".claude"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    var bootstrapResults: [Int32] = []
    var sleeps: [TimeInterval] = []
    /// CLIs the fake PATH lookup finds, by name, and what their `mcp list` prints.
    var onPath: [String: String] = [:]
    var addStatus: Int32 = 0
    var runnerCalls: [[String]] = []

    func runner(_ args: [String]) -> (status: Int32, stdout: String) {
        runnerCalls.append(args)
        let name = URL(filePath: args[0]).lastPathComponent
        if args.dropFirst().starts(with: ["mcp", "list"]) { return (0, onPath[name] ?? "") }
        if args.dropFirst().starts(with: ["mcp", "add"]) { return (addStatus, "") }
        return (1, "")
    }

    func find(_ name: String) -> String? {
        onPath[name] == nil ? nil : "/fake/bin/\(name)"
    }

    #if os(Linux)
    var lingerDirectory: URL { dir.appending(path: "linger") }
    var unit: URL { home.appending(path: ".config/systemd/user/headroomd.service") }
    var placementOverride: SystemdUnit.Placement?
    var placement: SystemdUnit.Placement { placementOverride ?? .init(choice: .listed(unit), candidates: [unit]) }
    var dataDirectory: URL { dir.appending(path: "data") }
    var systemctlCalls: [[String]] = []
    /// Exit status per systemctl subcommand; anything not listed succeeds.
    var systemctlStatus: [String: Int32] = [:]

    func install(agents: Bool) -> (Int32, [String], [String]) {
        var out: [String] = []
        var err: [String] = []
        let code = Install.run(
            agents: agents, home: home, sourceDir: source, dataDirectory: dataDirectory, placement: placement,
            user: "tester", lingerDirectory: lingerDirectory,
            now: Date(timeIntervalSince1970: 1_800_000_000),
            systemctl: { args in
                self.systemctlCalls.append(args)
                return self.systemctlStatus[args[0]] ?? 0
            },
            runner: runner, find: find, out: { out.append($0) }, err: { err.append($0) })
        return (code, out, err)
    }

    func uninstall() -> (Int32, [String]) {
        var out: [String] = []
        let code = Install.uninstall(
            home: home, dataDirectory: dataDirectory, units: placement.candidates,
            now: Date(timeIntervalSince1970: 1_800_000_001),
            systemctl: { self.systemctlCalls.append($0); return 0 }, runner: runner, find: find,
            out: { out.append($0) }, err: { _ in })
        return (code, out)
    }
    #else
    func install(agents: Bool, bootstrapStatus: Int32 = 0) -> (Int32, [String], [String]) {
        var out: [String] = []
        var err: [String] = []
        let code = Install.run(
            agents: agents, home: home, sourceDir: source, uid: 501, now: Date(timeIntervalSince1970: 1_800_000_000),
            launchctl: { args in
                self.launchctlCalls.append(args)
                guard args.first == "bootstrap" else { return 0 }
                return self.bootstrapResults.isEmpty ? bootstrapStatus : self.bootstrapResults.removeFirst()
            },
            sleep: { self.sleeps.append($0) }, runner: runner, find: find,
            out: { out.append($0) }, err: { err.append($0) })
        return (code, out, err)
    }

    func uninstall() -> (Int32, [String]) {
        var out: [String] = []
        let code = Install.uninstall(
            home: home, dataDirectory: dir.appending(path: "data"), uid: 501,
            now: Date(timeIntervalSince1970: 1_800_000_001),
            launchctl: { self.launchctlCalls.append($0); return 0 }, runner: runner, find: find,
            out: { out.append($0) }, err: { _ in })
        return (code, out)
    }
    #endif
}

@Suite struct InstallRunTests {
    #if os(macOS)
    @Test func installsBinariesPlistAndBootstraps() throws {
        let h = try Home()
        let (code, _, _) = h.install(agents: false)
        #expect(code == 0)
        let bin = h.home.appending(path: ".local/bin")
        #expect(try String(contentsOf: bin.appending(path: "headroomd"), encoding: .utf8) == "bin-headroomd")
        let plistURL = h.home.appending(path: "Library/LaunchAgents/io.github.llinder.headroom.plist")
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        #expect(plist["ProgramArguments"] as? [String] == [bin.appending(path: "headroomd").path])
        #expect(
            h.launchctlCalls == [
                ["bootout", "gui/501/io.github.llinder.headroom"], ["bootstrap", "gui/501", plistURL.path],
            ])
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: ".claude/settings.json").path))
    }
    #endif

    @Test func reinstallReplacesBinaries() throws {
        let h = try Home()
        _ = h.install(agents: false)
        try Data("new".utf8).write(to: h.source.appending(path: "headroomd"))
        _ = h.install(agents: false)
        #expect(try String(contentsOf: h.home.appending(path: ".local/bin/headroomd"), encoding: .utf8) == "new")
    }

    #if os(macOS)
    @Test func bootstrapFailureReturnsOne() throws {
        let h = try Home()
        let (code, _, err) = h.install(agents: false, bootstrapStatus: 5)
        #expect(code == 1)
        #expect(!err.isEmpty)
    }
    #endif

    @Test func agentsMergesBacksUpAndSkipsMissingDirs() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        let (code, out, _) = h.install(agents: true)
        #expect(code == 0)
        let written = try Data(contentsOf: settings)
        let abs = h.home.appending(path: ".local/bin/headroom").path
        #expect(try commands(written).contains("\(abs) agent-hook claude"))
        let backup = h.home.appending(path: ".claude/settings.json.headroom-backup-1800000000")
        #expect(try Data(contentsOf: backup) == Data(existing.utf8))
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: ".codex").path))
        #expect(out.contains { $0.contains("\(abs) statusline") })

        let claudeDir = h.home.appending(path: ".claude").path
        let before = try FileManager.default.contentsOfDirectory(atPath: claudeDir)
        _ = h.install(agents: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: claudeDir).count == before.count)
    }

    @Test func installAgentsWritesBothEventsForBothTools() throws {
        let h = try Home()
        try FileManager.default.createDirectory(at: h.home.appending(path: ".codex"), withIntermediateDirectories: true)
        let (_, out, _) = h.install(agents: true)
        let abs = h.home.appending(path: ".local/bin/headroom").path
        for (path, tool) in [(".claude/settings.json", "claude"), (".codex/hooks.json", "codex")] {
            let data = try Data(contentsOf: h.home.appending(path: path))
            #expect(try commands(data) == ["\(abs) agent-hook \(tool)"])
            #expect(try commands(data, event: "PreToolUse") == ["\(abs) agent-hook pretool \(tool)"])
            let hooks = try #require(try object(data)["hooks"] as? [String: Any])
            let group = try #require((hooks["PreToolUse"] as? [[String: Any]])?.first)
            #expect(group["matcher"] as? String == "Bash")
        }
        #expect(out.contains("codex: approve the new headroom hooks when Codex asks you to trust them"))
    }

    @Test func codexUserHooksSurviveInstall() throws {
        let h = try Home()
        let codex = h.home.appending(path: ".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        let user = #"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh"}]}]}}"#
        try Data(user.utf8).write(to: codex.appending(path: "hooks.json"))
        _ = h.install(agents: true)
        let data = try Data(contentsOf: codex.appending(path: "hooks.json"))
        let abs = h.home.appending(path: ".local/bin/headroom").path
        #expect(try commands(data, event: "PreToolUse") == ["mine.sh", "\(abs) agent-hook pretool codex"])
        #expect(try commands(data) == ["\(abs) agent-hook codex"])
    }

    @Test func codexMessageOnlyWhenWritten() throws {
        let h = try Home()
        try FileManager.default.createDirectory(at: h.home.appending(path: ".codex"), withIntermediateDirectories: true)
        let note = "codex: approve the new headroom hooks when Codex asks you to trust them"
        let (_, first, _) = h.install(agents: true)
        #expect(first.contains(note))
        let (_, second, _) = h.install(agents: true)
        #expect(!second.contains(note))
    }

    @Test func installedFileIsLeftByteIdentical() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        let abs = h.home.appending(path: ".local/bin/headroom").path
        let installed = Data(
            #"""
            { "zeta": 1, "hooks": {"SessionStart": [{"hooks": [{"command": "\#(abs) agent-hook claude"}]}],
            "PreToolUse": [{"matcher": "Bash", "hooks": [{"command": "\#(abs) agent-hook pretool claude"}]}]} }
            """#.utf8)
        try installed.write(to: settings)
        let (_, out, _) = h.install(agents: true)
        #expect(try Data(contentsOf: settings) == installed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.home.appending(path: ".claude").path) == ["settings.json"])
        #expect(!out.contains { $0.hasPrefix("updated") })
    }

    @Test func nonObjectFileIsLeftAlone() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data("[1,2]".utf8).write(to: settings)
        let (_, _, err) = h.install(agents: true)
        #expect(try Data(contentsOf: settings) == Data("[1,2]".utf8))
        #expect(err.contains { $0.contains("settings.json") })
    }

    #if os(macOS)
    @Test func uninstallRemovesEverythingOursAndKeepsData() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        _ = h.install(agents: true)
        h.launchctlCalls = []
        let (code, out) = h.uninstall()
        #expect(code == 0)
        #expect(h.launchctlCalls == [["bootout", "gui/501/io.github.llinder.headroom"]])
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: h.home.appending(path: ".local/bin/headroom").path))
        #expect(!fm.fileExists(atPath: h.home.appending(path: ".local/bin/headroomd").path))
        #expect(!fm.fileExists(atPath: h.home.appending(path: "Library/LaunchAgents/io.github.llinder.headroom.plist").path))
        #expect(try commands(Data(contentsOf: settings)) == ["bash herdr-agent-state.sh session"])
        #expect(out.contains { $0.contains("data") && $0.contains("kept") })
    }
    #endif

    #if os(macOS)
    @Test func bootstrapRetriesAfterTransientFailure() throws {
        let h = try Home()
        h.bootstrapResults = [5, 0]
        let (code, _, _) = h.install(agents: false)
        #expect(code == 0)
        #expect(h.launchctlCalls.filter { $0.first == "bootstrap" }.count == 2)
        #expect(h.sleeps == [0.2])
    }
    #endif

    #if os(macOS)
    @Test func bootstrapGivesUpAfterFiveAttempts() throws {
        let h = try Home()
        let (code, _, _) = h.install(agents: false, bootstrapStatus: 5)
        #expect(code == 1)
        #expect(h.launchctlCalls.filter { $0.first == "bootstrap" }.count == 5)
    }
    #endif

    @Test func unreadableFileIsLeftAlone() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: settings.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path) }
        let (_, _, err) = h.install(agents: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        #expect(try Data(contentsOf: settings) == Data(existing.utf8))
        #expect(err.contains { $0.contains("settings.json") && $0.contains("unreadable") })
        let names = try FileManager.default.contentsOfDirectory(atPath: h.home.appending(path: ".claude").path)
        #expect(names == ["settings.json"])
    }

    @Test func symlinkedConfigStaysASymlink() throws {
        let h = try Home()
        let elsewhere = h.dir.appending(path: "dotfiles")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let target = elsewhere.appending(path: "settings.json")
        try Data(existing.utf8).write(to: target)
        let link = h.home.appending(path: ".claude/settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        _ = h.install(agents: true)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(try commands(Data(contentsOf: target)).contains { $0.contains("headroom agent-hook claude") })
        _ = h.uninstall()
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
        #expect(try commands(Data(contentsOf: target)) == ["bash herdr-agent-state.sh session"])
    }

    @Test func existingBackupIsNotClobberedAndKeepsMode() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        let taken = h.home.appending(path: ".claude/settings.json.headroom-backup-1800000000")
        try Data("older".utf8).write(to: taken)
        _ = h.install(agents: true)
        #expect(try Data(contentsOf: taken) == Data("older".utf8))
        let next = h.home.appending(path: ".claude/settings.json.headroom-backup-1800000000-1")
        #expect(try Data(contentsOf: next) == Data(existing.utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: next.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    #if os(macOS)
    @Test func missingSourceBinaryInstallsNothing() throws {
        let h = try Home()
        try FileManager.default.removeItem(at: h.source.appending(path: "headroomd"))
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(!err.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: ".local/bin/headroom").path))
        #expect(h.launchctlCalls.isEmpty)
    }
    #endif

    @Test func uninstallOnEmptyHomeSucceeds() throws {
        let h = try Home()
        let (code, _) = h.uninstall()
        #expect(code == 0)
    }

    @Test func configModeSurvivesInstallAndUninstall() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        func mode() throws -> Int? {
            (try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as? NSNumber)?.intValue
        }
        _ = h.install(agents: true)
        #expect(try mode() == 0o600)
        _ = h.uninstall()
        #expect(try mode() == 0o600)
    }

    @Test func newConfigIsCreatedPrivate() throws {
        let h = try Home()
        _ = h.install(agents: true)
        let settings = h.home.appending(path: ".claude/settings.json")
        let mode = try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func uninstallNeverCreatesMissingConfig() throws {
        let h = try Home()
        _ = h.uninstall()
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: ".claude/settings.json").path))
    }

    @Test func mcpRegistersWhenAbsentAndSkipsWhenPresent() throws {
        let h = try Home()
        let abs = h.home.appending(path: ".local/bin/headroom").path
        h.onPath = [
            "claude": "Checking MCP server health…\n\nother: /bin/other mcp - ✔ Connected\n",
            "codex": "Name      Command                Args\nheadroom  /old/headroom  mcp\n",
        ]
        let (code, out, _) = h.install(agents: true)
        #expect(code == 0)
        #expect(
            h.runnerCalls == [
                ["/fake/bin/claude", "mcp", "list"],
                ["/fake/bin/claude", "mcp", "add", "--scope", "user", "headroom", "--", abs, "mcp"],
                ["/fake/bin/codex", "mcp", "list"],
            ])
        #expect(out.contains("claude: registered the headroom MCP server"))
        #expect(out.contains("codex: headroom MCP server already registered"))

        h.runnerCalls = []
        h.onPath = ["codex": "No MCP servers configured yet.\n"]
        _ = h.install(agents: true)
        #expect(
            h.runnerCalls == [["/fake/bin/codex", "mcp", "list"], ["/fake/bin/codex", "mcp", "add", "headroom", "--", abs, "mcp"]])
    }

    /// `claude mcp list` health-checks every server and can take ~30 s, so the user is told before it starts.
    @Test func mcpCheckAnnouncesItselfOnlyWhenACLIIsPresent() throws {
        let h = try Home()
        h.onPath = ["claude": ""]
        let (_, out, _) = h.install(agents: true)
        let notice = try #require(out.firstIndex(of: "checking MCP registrations…"))
        let registered = try #require(out.firstIndex(of: "claude: registered the headroom MCP server"))
        #expect(notice < registered)
        #expect(out.filter { $0 == "checking MCP registrations…" }.count == 1)

        h.onPath = [:]
        let (_, quiet, _) = h.install(agents: true)
        #expect(!quiet.contains("checking MCP registrations…"))
    }

    @Test func mcpNameMustMatchExactly() throws {
        let h = try Home()
        h.onPath = ["claude": "headroom-dev: /x/headroom mcp - ✔ Connected\nnotes: /git/headroom/run - ✔ Connected\n"]
        _ = h.install(agents: true)
        #expect(h.runnerCalls.contains { $0.contains("add") })
    }

    @Test func mcpAddFailureIsReportedAndInstallSucceeds() throws {
        let h = try Home()
        h.onPath = ["claude": ""]
        h.addStatus = 1
        let (code, _, err) = h.install(agents: true)
        #expect(code == 0)
        #expect(err.contains { $0.contains("claude mcp add") && $0.contains("status 1") })

        h.runnerCalls = []
        _ = h.install(agents: false)
        #expect(h.runnerCalls.isEmpty)
    }

    @Test func uninstallRemovesMCPRegistrations() throws {
        let h = try Home()
        h.onPath = ["claude": "", "codex": ""]
        let (code, _) = h.uninstall()
        #expect(code == 0)
        #expect(
            h.runnerCalls == [
                ["/fake/bin/claude", "mcp", "remove", "--scope", "user", "headroom"],
                ["/fake/bin/codex", "mcp", "remove", "headroom"],
            ])
    }

    @Test func noCLIsOnPathRunsNothing() throws {
        let h = try Home()
        _ = h.install(agents: true)
        _ = h.uninstall()
        #expect(h.runnerCalls.isEmpty)
    }
}

#if os(Linux)
@Suite struct SystemdInstallTests {
    private static let unitPath = ".config/systemd/user/headroomd.service"

    @Test func unitRunsTheRecorderAndRestartsIt() {
        let unit = SystemdUnit.contents(binary: "/home/u/.local/bin/headroomd", dataDirectory: "/home/u/data/headroom")
        #expect(unit.contains("ExecStart=\"/home/u/.local/bin/headroomd\"\n"))
        #expect(unit.contains("Environment=\"HEADROOM_ROOT=/home/u/data/headroom\"\n"))
        #expect(unit.contains("Type=exec\n"), "a binary that can't start fails the restart")
        #expect(unit.contains("Restart=always\n"))
        #expect(unit.contains("RestartSec=10\n"))
        #expect(unit.contains("WantedBy=default.target\n"))
    }

    @Test func unitPathIsQuotedAndEscaped() {
        #expect(SystemdUnit.quoted("/home/a b/100%/x\"y") == #""/home/a b/100%%/x\"y""#)
    }

    @Test func installsBinariesUnitAndStartsIt() throws {
        let h = try Home()
        try FileManager.default.createDirectory(at: h.lingerDirectory, withIntermediateDirectories: true)
        try Data().write(to: h.lingerDirectory.appending(path: "tester"))
        let (code, out, err) = h.install(agents: false)
        #expect(code == 0)
        #expect(err.isEmpty)
        let bin = h.home.appending(path: ".local/bin")
        #expect(try String(contentsOf: bin.appending(path: "headroomd"), encoding: .utf8) == "bin-headroomd")
        let unit = try String(contentsOf: h.home.appending(path: Self.unitPath), encoding: .utf8)
        #expect(unit.contains("ExecStart=\"\(bin.appending(path: "headroomd").path)\""))
        #expect(unit.contains("Environment=\"HEADROOM_ROOT=\(h.dataDirectory.path)\""), "the recorder writes where the CLI reads")
        #expect(h.systemctlCalls == [["daemon-reload"], ["enable", "headroomd.service"], ["restart", "headroomd.service"]])
        #expect(out.contains { $0.contains("started headroomd.service") })
        #expect(!out.contains { $0.contains("linger") }, "linger is on, so there is nothing to say")
    }

    /// Real `systemctl --user` output from systemd 255: a plain manager; the same manager after
    /// `~/.config/environment.d/50-xdg.conf` set `XDG_CONFIG_HOME=~/cfg` and a `daemon-reload`, so that
    /// `show-environment` has it and `UnitPath` doesn't (S3); and a manager started with `XDG_CONFIG_HOME=~/mgr`, as
    /// pam_env or a `user@.service` drop-in does (S4).
    private enum Systemd255 {
        static let unitPath = """
            UnitPath=/home/ubuntu/.config/systemd/user.control /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early /home/ubuntu/.config/systemd/user /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator /home/ubuntu/.local/share/systemd/user /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late

            """
        static let environment = """
            HOME=/home/ubuntu
            LANG=C.UTF-8
            LOGNAME=ubuntu
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin
            SHELL=/bin/bash
            USER=ubuntu
            XDG_RUNTIME_DIR=/run/user/1000

            """
        static let environmentD = environment + "XDG_CONFIG_HOME=/home/ubuntu/cfg\n"
        static let managerUnitPath = """
            UnitPath=/home/ubuntu/mgr/systemd/user.control /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early /home/ubuntu/mgr/systemd/user /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator /home/ubuntu/.local/share/systemd/user /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late

            """
        static let managerEnvironment = """
            HOME=/home/ubuntu
            LANG=C.UTF-8
            LOGNAME=ubuntu
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin
            SHELL=/bin/bash
            USER=ubuntu
            XDG_CONFIG_HOME=/home/ubuntu/mgr
            XDG_RUNTIME_DIR=/run/user/1000

            """
        /// A manager started with `XDG_CONFIG_HOME="/home/ubuntu/my cfg"` (E1).
        static let spacedConfigUnitPath = #"UnitPath="/home/ubuntu/my cfg/systemd/user.control" /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early "/home/ubuntu/my cfg/systemd/user" /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator /home/ubuntu/.local/share/systemd/user /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late"# + "\n"
        /// Plain managers for users whose passwd home is `/home/sp ace` (E8), `/home/o'neil` and `/home/q"d$`b\s`.
        static let spacedHomeUnitPath = #"UnitPath="/home/sp ace/.config/systemd/user.control" /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early "/home/sp ace/.config/systemd/user" /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator "/home/sp ace/.local/share/systemd/user" /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late"# + "\n"
        static let apostropheHomeUnitPath = #"UnitPath="/home/o'neil/.config/systemd/user.control" /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early "/home/o'neil/.config/systemd/user" /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator "/home/o'neil/.local/share/systemd/user" /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late"# + "\n"
        static let escapedHomeUnitPath = #"UnitPath="/home/q\"d\$\`b\\s/.config/systemd/user.control" /run/user/1000/systemd/user.control /run/user/1000/systemd/transient /run/user/1000/systemd/generator.early "/home/q\"d\$\`b\\s/.config/systemd/user" /etc/xdg/systemd/user /etc/systemd/user /run/user/1000/systemd/user /run/systemd/user /run/user/1000/systemd/generator "/home/q\"d\$\`b\\s/.local/share/systemd/user" /usr/local/share/systemd/user /usr/share/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /run/user/1000/systemd/generator.late"# + "\n"
    }

    private static func described(_ choice: SystemdUnit.Choice) -> String {
        switch choice {
        case let .listed(unit): "listed \(unit.path)"
        case let .unconfirmed(unit): "unconfirmed \(unit.path)"
        case let .unlisted(unitPath): "unlisted \(unitPath)"
        }
    }

    /// The user manager, not the installing shell or `show-environment`, decides where units are read from: its
    /// `UnitPath` is asked.
    @Test func unitGoesWhereTheUserManagerLooks() {
        typealias Answer = (status: Int32, stdout: String)
        var queries: [[String]] = []
        func place(shell: [String: String] = [:], unitPath: Answer, environment: Answer)
            -> (choice: String, stale: [String], candidates: [String])
        {
            queries = []
            let placed = SystemdUnit.placement(
                home: URL(filePath: "/home/ubuntu", directoryHint: .isDirectory), shellEnvironment: shell
            ) { args in
                queries.append(args)
                switch args {
                case ["show", "-p", "UnitPath"]: return unitPath
                case ["show-environment"]: return environment
                default: return (1, "")
                }
            }
            return (Self.described(placed.choice), placed.stale.map(\.path), placed.candidates.map(\.path))
        }
        let dotConfig = "/home/ubuntu/.config/systemd/user/headroomd.service"
        let cfg = "/home/ubuntu/cfg/systemd/user/headroomd.service"
        let mgr = "/home/ubuntu/mgr/systemd/user/headroomd.service"
        // "Failed to connect to bus: No medium found" goes to stderr.
        let down: Answer = (1, "")

        let plain = place(unitPath: (0, Systemd255.unitPath), environment: (0, Systemd255.environment))
        #expect(plain.choice == "listed \(dotConfig)")
        #expect(plain.stale.isEmpty)
        #expect(queries == [["show-environment"], ["show", "-p", "UnitPath"]])

        let shellOnly = place(
            shell: ["XDG_CONFIG_HOME": "/home/ubuntu/cfg"], unitPath: (0, Systemd255.unitPath),
            environment: (0, Systemd255.environment))
        #expect(shellOnly.choice == "listed \(dotConfig)", "an XDG_CONFIG_HOME exported in .zshrc never reaches the manager")
        #expect(shellOnly.stale == [cfg], "a unit an earlier install wrote there is cleaned up")

        let environmentD = place(unitPath: (0, Systemd255.unitPath), environment: (0, Systemd255.environmentD))
        #expect(environmentD.choice == "listed \(dotConfig)", "show-environment has ~/cfg, UnitPath doesn't (S3)")
        #expect(environmentD.stale == [cfg])

        let manager = place(unitPath: (0, Systemd255.managerUnitPath), environment: (0, Systemd255.managerEnvironment))
        #expect(manager.choice == "listed \(mgr)", "the manager's own XDG_CONFIG_HOME (S4)")
        #expect(manager.stale == [dotConfig])
        let pamEnv = place(
            shell: ["XDG_CONFIG_HOME": "/home/ubuntu/mgr"], unitPath: (0, Systemd255.managerUnitPath),
            environment: (0, Systemd255.managerEnvironment))
        #expect(pamEnv.choice == "listed \(mgr)")
        #expect(pamEnv.stale == [dotConfig])
        #expect(pamEnv.candidates == [dotConfig, mgr])
        let importedEnvironmentD = place(
            shell: ["XDG_CONFIG_HOME": "/home/ubuntu/cfg"], unitPath: (0, Systemd255.managerUnitPath),
            environment: (0, Systemd255.environmentD))
        #expect(
            importedEnvironmentD.choice == "listed \(mgr)",
            "~/mgr/environment.d names ~/cfg for show-environment and the session, not for the manager's search path (E4)")
        #expect(importedEnvironmentD.candidates == [dotConfig, cfg, mgr], "so uninstall finds the unit too")
        #expect(importedEnvironmentD.stale == [dotConfig, cfg])
        #expect(
            place(unitPath: (0, "UnitPath=/opt/units/systemd/user.control /opt/units/systemd/user\n"), environment: down)
                .candidates == [dotConfig, "/opt/units/systemd/user/headroomd.service"])
        #expect(
            place(unitPath: (0, "UnitPath=/opt/units /opt/units/systemd/user.control\n"), environment: down).candidates
                == [dotConfig], "only a leading user.control names the manager's config home")

        let unanswered = place(shell: ["XDG_CONFIG_HOME": "/home/ubuntu/mgr"], unitPath: down, environment: down)
        #expect(unanswered.choice == "unconfirmed \(dotConfig)", "no manager answered: systemd's default")
        #expect(unanswered.stale.isEmpty, "the shell's XDG_CONFIG_HOME may be the manager's, holding the live unit (S5)")
        #expect(unanswered.candidates == [dotConfig, mgr], "uninstall still removes every copy")
        #expect(
            place(unitPath: (1, Systemd255.unitPath), environment: (0, Systemd255.environment)).choice
                == "unconfirmed \(dotConfig)", "a failed query's output isn't trusted")
        #expect(
            place(unitPath: (0, "UnitPath=\n"), environment: (0, Systemd255.environment)).choice == "unconfirmed \(dotConfig)")
        #expect(
            place(unitPath: (0, String(Systemd255.unitPath.dropFirst("UnitPath=".count))), environment: (0, Systemd255.environment))
                .choice == "unconfirmed \(dotConfig)", "only the UnitPath= line is the search path")
        #expect(
            place(
                unitPath: (0, "UnitPath=/home/ubuntu/mgr/systemd/user /usr/lib/systemd/user\n"),
                environment: (1, Systemd255.managerEnvironment)
            ).choice == "unlisted /home/ubuntu/mgr/systemd/user /usr/lib/systemd/user", "nor is a failed show-environment's")
        #expect(
            place(unitPath: (0, Systemd255.managerUnitPath), environment: (1, Systemd255.managerEnvironment)).choice
                == "listed \(mgr)", "UnitPath names the manager's config home itself")

        #expect(
            place(unitPath: (0, "UnitPath=/opt/units\n"), environment: (0, Systemd255.managerEnvironment)).choice
                == "unlisted /opt/units", "SYSTEMD_UNIT_PATH replaced the search path: nowhere to put the unit")
        #expect(place(unitPath: (0, "UnitPath=/opt/units\n"), environment: down).stale.isEmpty)
        #expect(
            place(unitPath: (0, "UnitPath=/home/ubuntu/.config/systemd/user.control /usr/lib/systemd/user\n"), environment: down)
                .choice.hasPrefix("unlisted"), "user.control is another directory")

        func candidates(_ environment: String, shell: [String: String] = [:]) -> [String] {
            place(shell: shell, unitPath: (0, Systemd255.unitPath), environment: (0, environment)).candidates
        }
        #expect(candidates("XDG_CONFIG_HOME=rel/cfg\n") == [dotConfig], "a relative XDG_CONFIG_HOME is ignored")
        #expect(candidates("", shell: ["XDG_CONFIG_HOME": "rel/cfg"]) == [dotConfig])
        #expect(candidates("XDG_CONFIG_HOME=\n") == [dotConfig])
        #expect(candidates("XDG_CONFIG_HOMEX=/srv/cfg\n") == [dotConfig])
        #expect(candidates("XDG_CONFIG_HOME=$'/srv/a\\nb'\n") == [dotConfig], "an unreadable value is ignored")
        #expect(candidates("XDG_CONFIG_HOME=$'/srv/my cfg/o\\'neil'\n") == [dotConfig, "/srv/my cfg/o'neil/systemd/user/headroomd.service"])
        #expect(
            candidates("XDG_CONFIG_HOME=/home/ubuntu/.config\n", shell: ["XDG_CONFIG_HOME": "/home/ubuntu/.config/"])
                == [dotConfig], "one place is one candidate")
    }

    /// systemd 255 quotes a `UnitPath` entry with a space or a shell-special character in it, and backslash-escapes
    /// `"`, `\`, `` ` `` and `$` inside. A home or `XDG_CONFIG_HOME` holding one still gets the unit (E1, E8).
    @Test func quotedUnitPathEntriesAreMatched() {
        func place(home: String, unitPath: String, environment: String) -> String {
            let placed = SystemdUnit.placement(
                home: URL(filePath: home, directoryHint: .isDirectory), shellEnvironment: [:]
            ) { args in args == ["show-environment"] ? (0, environment) : (0, unitPath) }
            return Self.described(placed.choice)
        }
        #expect(
            place(
                home: "/home/ubuntu", unitPath: Systemd255.spacedConfigUnitPath,
                environment: "HOME=/home/ubuntu\nXDG_CONFIG_HOME=$'/home/ubuntu/my cfg'\n")
                == "listed /home/ubuntu/my cfg/systemd/user/headroomd.service")
        #expect(
            place(home: "/home/sp ace", unitPath: Systemd255.spacedHomeUnitPath, environment: "HOME=$'/home/sp ace'\n")
                == "listed /home/sp ace/.config/systemd/user/headroomd.service")
        #expect(
            place(home: "/home/o'neil", unitPath: Systemd255.apostropheHomeUnitPath, environment: #"HOME=$'/home/o\'neil'"#)
                == "listed /home/o'neil/.config/systemd/user/headroomd.service")
        #expect(
            place(home: #"/home/q"d$`b\s"#, unitPath: Systemd255.escapedHomeUnitPath, environment: "")
                == #"listed /home/q"d$`b\s/.config/systemd/user/headroomd.service"#)

        #expect(
            place(
                home: "/home/ubuntu", unitPath: "UnitPath=/home/ubuntu/my cfg/systemd/user /usr/lib/systemd/user\n",
                environment: "XDG_CONFIG_HOME=/home/ubuntu/my cfg\n")
                == "listed /home/ubuntu/my cfg/systemd/user/headroomd.service", "a version that prints entries raw")
        #expect(
            place(
                home: "/home/ubuntu", unitPath: #"UnitPath="/srv/a /home/ubuntu/.config/systemd/user b" /usr/lib/systemd/user"#,
                environment: "HOME=/home/ubuntu\n"
            ).hasPrefix("unlisted"), "a directory named inside a quoted entry is not an entry")
        #expect(SystemdUnit.unitPathEntries(#""/a\001b/systemd/user" "/c d" /e"#) == ["/c d", "/e"])
        #expect(SystemdUnit.unitPathEntries(#"/a "/b c"#) == ["/a"], "an unterminated entry is dropped")
    }

    /// `/home` linked to `/var/home` (Fedora Silverblue): the manager lists the resolved path, the shell's home is the
    /// linked one.
    @Test func unitPathIsMatchedThroughSymlinks() throws {
        let h = try Home()
        let real = h.dir.appending(path: "var-home")
        let linked = h.dir.appending(path: "home-link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)
        let placed = SystemdUnit.placement(home: linked, shellEnvironment: [:]) { args in
            args == ["show-environment"]
                ? (0, "HOME=\(real.path)\n")
                : (0, "UnitPath=\(real.path)/.config/systemd/user.control \(real.path)/.config/systemd/user /usr/lib/systemd/user\n")
        }
        #expect(Self.described(placed.choice) == "listed \(linked.path)/.config/systemd/user/headroomd.service")
    }

    @Test func staleCopiesGoOnInstallAndEveryCopyOnUninstall() throws {
        let h = try Home()
        let fm = FileManager.default
        let unit = h.dir.appending(path: "manager-config/systemd/user/headroomd.service")
        let stale = h.home.appending(path: Self.unitPath)
        h.placementOverride = .init(choice: .listed(unit), candidates: [stale, unit])
        let staleWants = stale.deletingLastPathComponent().appending(path: "default.target.wants/headroomd.service")
        func placeStale() throws {
            try fm.createDirectory(at: staleWants.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("old unit".utf8).write(to: stale)
            try fm.createSymbolicLink(at: staleWants, withDestinationURL: stale)
        }
        try placeStale()
        let (code, _, err) = h.install(agents: false)
        #expect(code == 0)
        #expect(err.isEmpty)
        #expect(try String(contentsOf: unit, encoding: .utf8).contains("ExecStart="))
        #expect(!fm.fileExists(atPath: stale.path), "an old unit elsewhere would shadow or outlive this one")
        #expect((try? fm.destinationOfSymbolicLink(atPath: staleWants.path)) == nil, "its enable link is gone too")

        try placeStale()
        _ = h.uninstall()
        #expect(!fm.fileExists(atPath: unit.path))
        #expect(!fm.fileExists(atPath: stale.path))
        #expect((try? fm.destinationOfSymbolicLink(atPath: staleWants.path)) == nil)
    }

    /// `~/.config` linked to the manager's config home (S6): the "stale" copy under the other name is the unit just
    /// written, and it stays, with its enable link.
    @Test func aStaleCopyThatIsTheUnitItselfStays() throws {
        let h = try Home()
        let fm = FileManager.default
        let mgr = h.dir.appending(path: "mgr")
        let mgrUnit = mgr.appending(path: "systemd/user/headroomd.service")
        let wants = mgr.appending(path: "systemd/user/default.target.wants/headroomd.service")
        try fm.createDirectory(at: wants.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: h.home.appending(path: ".config"), withDestinationURL: mgr)
        try Data("old unit".utf8).write(to: mgrUnit)
        try fm.createSymbolicLink(at: wants, withDestinationURL: mgrUnit)
        h.placementOverride = SystemdUnit.placement(home: h.home, shellEnvironment: [:]) { args in
            args == ["show-environment"]
                ? (0, "HOME=\(h.home.path)\nXDG_CONFIG_HOME=\(mgr.path)\n")
                : (0, "UnitPath=\(mgr.path)/systemd/user.control \(mgr.path)/systemd/user /usr/lib/systemd/user\n")
        }
        #expect(h.placement.stale.map(\.path) == [mgrUnit.path], "the same file, under the manager's name for it")
        let (code, _, err) = h.install(agents: false)
        #expect(code == 0)
        #expect(err.isEmpty)
        #expect(try String(contentsOf: mgrUnit, encoding: .utf8).contains("ExecStart="), "the new unit is still there")
        #expect((try? fm.destinationOfSymbolicLink(atPath: wants.path)) != nil, "and so is its enable link")
    }

    /// `su -`, `sudo -iu` or ssh without `XDG_RUNTIME_DIR`: no manager answers, and the shell's `XDG_CONFIG_HOME`
    /// is the manager's own (pam_env), where the working unit is (S5).
    @Test func unansweredManagerRemovesNoOtherCopy() throws {
        let h = try Home()
        let fm = FileManager.default
        let live = h.home.appending(path: "mgr/systemd/user/headroomd.service")
        let wants = live.deletingLastPathComponent().appending(path: "default.target.wants/headroomd.service")
        try fm.createDirectory(at: wants.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("live unit".utf8).write(to: live)
        try fm.createSymbolicLink(at: wants, withDestinationURL: live)
        h.placementOverride = SystemdUnit.placement(
            home: h.home, shellEnvironment: ["XDG_CONFIG_HOME": h.home.appending(path: "mgr").path]
        ) { _ in (1, "") }
        h.systemctlStatus = ["daemon-reload": 1]
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(try String(contentsOf: live, encoding: .utf8) == "live unit")
        #expect((try? fm.destinationOfSymbolicLink(atPath: wants.path)) != nil)
        #expect(fm.fileExists(atPath: h.unit.path), "the unit is written to systemd's default")
        #expect(err.contains { $0.contains("no systemd user manager") && $0.contains("couldn't be confirmed") })
        #expect(err.contains { $0.contains("loginctl enable-linger tester") })
        #expect(err.contains { $0.contains("\(h.home.path)/.local/bin/headroom install") })
        #expect(!err.contains { $0.contains("enable --now") }, "enabling a unit the manager may not read would fail")
        #expect(h.systemctlCalls == [["daemon-reload"]])
    }

    /// The manager reloads, but its `UnitPath` couldn't be read: the install goes on, and says where it put the unit
    /// without checking.
    @Test func unreadSearchPathIsReported() throws {
        let h = try Home()
        h.placementOverride = SystemdUnit.placement(home: h.home, shellEnvironment: [:]) { _ in (1, "") }
        let (code, _, err) = h.install(agents: false)
        #expect(code == 0)
        #expect(err.contains { $0.contains("couldn't be read") && $0.contains("\(h.unit.path), unchecked") })
        #expect(h.systemctlCalls == [["daemon-reload"], ["enable", "headroomd.service"], ["restart", "headroomd.service"]])
    }

    @Test func managerReadingNoCandidateInstallsNothing() throws {
        let h = try Home()
        let fm = FileManager.default
        h.placementOverride = SystemdUnit.placement(home: h.home, shellEnvironment: [:]) { args in
            args == ["show-environment"] ? (0, "HOME=\(h.home.path)\n") : (0, "UnitPath=/opt/units\n")
        }
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(err.contains { $0.contains("/opt/units") && $0.contains("\(h.home.path)/.config/systemd/user") })
        #expect(!fm.fileExists(atPath: h.home.appending(path: ".local/bin/headroom").path))
        #expect(!fm.fileExists(atPath: h.unit.path))
        #expect(h.systemctlCalls.isEmpty)
    }

    @Test func lingerOffIsReported() throws {
        let h = try Home()
        let (code, out, _) = h.install(agents: false)
        #expect(code == 0)
        #expect(out.contains { $0.contains("linger is off") && $0.contains("loginctl enable-linger tester") })
    }

    /// The manager answered the `UnitPath` query, so a failed reload is a failed reload (a D-Bus denial or a
    /// timeout), not a missing manager.
    @Test func failedReloadAfterTheManagerAnsweredSaysSo() throws {
        let h = try Home()
        h.systemctlStatus = ["daemon-reload": 1]
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(err.contains { $0.contains("daemon-reload failed with status 1") && $0.contains(h.unit.path) })
        #expect(!err.contains { $0.contains("no systemd user manager") || $0.contains("enable-linger") })
        #expect(err.contains { $0.contains("enable --now headroomd.service") }, "the manager confirmed where the unit is")
        #expect(h.systemctlCalls == [["daemon-reload"]], "nothing to enable before a reload")
        #expect(FileManager.default.fileExists(atPath: h.home.appending(path: Self.unitPath).path))
        #expect(FileManager.default.fileExists(atPath: h.home.appending(path: ".local/bin/headroomd").path))
    }

    @Test func failedRestartReturnsOne() throws {
        let h = try Home()
        h.systemctlStatus = ["restart": 5]
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(err.contains { $0.contains("restart headroomd.service") && $0.contains("5") })
    }

    @Test func missingSourceBinaryInstallsNothing() throws {
        let h = try Home()
        try FileManager.default.removeItem(at: h.source.appending(path: "headroomd"))
        let (code, _, err) = h.install(agents: false)
        #expect(code == 1)
        #expect(!err.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: ".local/bin/headroom").path))
        #expect(!FileManager.default.fileExists(atPath: h.home.appending(path: Self.unitPath).path))
        #expect(h.systemctlCalls.isEmpty)
    }

    @Test func agentHooksUseLocalBin() throws {
        let h = try Home()
        let (code, _, _) = h.install(agents: true)
        #expect(code == 0)
        let exe = h.home.appending(path: ".local/bin/headroom").path
        let settings = try Data(contentsOf: h.home.appending(path: ".claude/settings.json"))
        #expect(try commands(settings) == ["\(exe) agent-hook claude"])
        #expect(try commands(settings, event: "PreToolUse") == ["\(exe) agent-hook pretool claude"])
    }

    @Test func uninstallStopsAndRemovesEverythingOursAndKeepsData() throws {
        let h = try Home()
        let settings = h.home.appending(path: ".claude/settings.json")
        try Data(existing.utf8).write(to: settings)
        _ = h.install(agents: true)
        h.systemctlCalls = []
        let (code, out) = h.uninstall()
        #expect(code == 0)
        #expect(h.systemctlCalls == [["disable", "--now", "headroomd.service"], ["daemon-reload"]])
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: h.home.appending(path: ".local/bin/headroom").path))
        #expect(!fm.fileExists(atPath: h.home.appending(path: ".local/bin/headroomd").path))
        #expect(!fm.fileExists(atPath: h.home.appending(path: Self.unitPath).path))
        #expect(try commands(Data(contentsOf: settings)) == ["bash herdr-agent-state.sh session"])
        #expect(out.contains { $0.contains("data") && $0.contains("kept") })
    }
}
#endif
