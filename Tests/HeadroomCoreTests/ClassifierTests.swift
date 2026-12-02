import Foundation
import Testing

@testable import HeadroomCore

struct ClassifierTests {
    static let me: UInt32 = 501

    func proc(_ pid: Int32, _ ppid: Int32, _ name: String, uid: UInt32 = ClassifierTests.me, path: String = "") -> ProcessIdentity {
        ProcessIdentity(key: ProcessKey(pid: pid, start: UInt64(pid)), ppid: ppid, uid: uid, name: name, path: path)
    }

    let classifier = Classifier(rules: .defaults, currentUID: ClassifierTests.me)

    @Test func ownRuleWins() {
        let procs = [proc(1, 0, "claude"), proc(2, 1, "go")]
        let out = classifier.classify(procs)
        #expect(out[procs[1].key] == .goBuilds)
        #expect(out[procs[0].key] == .agents)
    }

    @Test func nearestAncestorInherits() {
        let procs = [proc(1, 0, "claude"), proc(2, 1, "zsh"), proc(3, 2, "foo.test"), proc(4, 3, "kubectl")]
        let out = classifier.classify(procs)
        #expect(out[procs[3].key] == .goBuilds)
        #expect(out[procs[1].key] == .agents)
    }

    @Test func globSuffixPrefix() {
        let procs = [proc(1, 0, "pkg.test"), proc(2, 0, "qemu-system-aarch64"), proc(3, 0, "my.tester")]
        #expect(classifier.ownGroup(procs[0]) == .goBuilds)
        #expect(classifier.ownGroup(procs[1]) == .containers)
        #expect(classifier.ownGroup(procs[2]) == nil)
        #expect(Classifier.globMatches("*foo*", "xfoox"))
        #expect(!Classifier.globMatches("*foo*", "bar"))
    }

    @Test func matchingIsCaseSensitive() {
        #expect(classifier.ownGroup(proc(1, 0, "Claude")) == nil)
    }

    #if os(macOS)
    @Test func pathPrefixRules() {
        let vscode = proc(1, 0, "Electron", path: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron")
        let other = proc(2, 0, "Electron", path: "/Applications/Other.app/Contents/MacOS/Electron")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let agent = proc(3, 0, "node", path: home + "/.claude/local/node")
        #expect(classifier.ownGroup(vscode) == .ide)
        #expect(classifier.ownGroup(other) == nil)
        #expect(classifier.ownGroup(agent) == .agents)
    }
    #endif

    @Test func otherUserUnclassifiedIsSystem() {
        let procs = [proc(1, 0, "launchd", uid: 0), proc(2, 1, "mdworker", uid: 0), proc(3, 0, "mystery")]
        let out = classifier.classify(procs)
        #expect(out[procs[1].key] == .system)
        #expect(out[procs[2].key] == .other)
    }

    @Test func missingParentAndCyclesTerminate() {
        let procs = [proc(5, 99, "a"), proc(6, 6, "b"), proc(7, 8, "c"), proc(8, 7, "d")]
        let out = classifier.classify(procs)
        #expect(out.count == 4)
        #expect(out.values.allSatisfy { $0 == .other })
    }

    @Test func fallbackIsNotInherited() {
        let parent = proc(1, 0, "launchd", uid: 0)
        let child = proc(2, 1, "mystery")
        for procs in [[parent, child], [child, parent]] {
            let out = classifier.classify(procs)
            #expect(out[parent.key] == .system)
            #expect(out[child.key] == .other)
        }
    }

    #if os(macOS)
    @Test func truncatedNameMatchesViaPath() {
        let vm = proc(
            1, 0, "com.apple.Virtualization.Virtua",
            path: "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine")
        #expect(classifier.ownGroup(vm) == .containers)
    }
    #endif

    #if os(Linux)
    @Test func linuxPathPrefixRules() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let vscode = proc(1, 0, "node", path: home + "/.vscode-server/cli/servers/Stable-x/server/node")
        let agent = proc(2, 0, "2.1.3", path: home + "/.local/share/claude/versions/2.1.3")
        let other = proc(3, 0, "node", path: "/usr/bin/node")
        #expect(classifier.ownGroup(vscode) == .ide)
        #expect(classifier.ownGroup(agent) == .agents)
        #expect(classifier.ownGroup(other) == nil)
    }

    /// `comm` is cut at 15 bytes, but the path's basename is whole.
    @Test func truncatedNameMatchesViaPath() {
        let shim = proc(1, 0, "containerd-shim", path: "/usr/bin/containerd-shim-runc-v2")
        #expect(classifier.ownGroup(shim) == .containers)
    }

    /// Whatever runs inside a container, and whatever rule its name would match, is the container's.
    @Test func containerizedProcessesAreContainers() {
        var build = proc(1, 0, "go", path: "/usr/local/go/bin/go")
        #expect(classifier.ownGroup(build) == .goBuilds)
        build.containerized = true
        #expect(classifier.ownGroup(build) == .containers)
        var child = proc(2, 1, "mystery")
        child.containerized = true
        #expect(classifier.classify([build, child])[child.key] == .containers)
    }

    @Test func systemGroupIsNamedForLinux() {
        #expect(WorkloadGroup.system.displayName == "Linux system")
        #expect(ReportGroup.system.displayName == "Linux system")
    }
    #endif

    @Test func invalidRulesFileFallsBack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("[1,2".utf8).write(to: url)
        let (rules, warning) = GroupRules.effective(from: url)
        #expect(rules == GroupRules.defaults)
        #expect(warning != nil)
        #expect(try Data(contentsOf: url) == Data("[1,2".utf8))
    }

    @Test func missingRulesFileIsNotCreated() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("groups.json")
        let (rules, warning) = GroupRules.effective(from: url)
        #expect(warning == nil)
        #expect(rules == GroupRules.defaults)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func rulesFileOverridesMatchBeforeDefaults() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = #"{"rules":[{"group":"agents","names":["my-agent"],"pathPrefixes":[]},{"group":"ide","names":["claude"],"pathPrefixes":[]}]}"#
        try Data(file.utf8).write(to: url)
        let (rules, warning) = GroupRules.effective(from: url)
        #expect(warning == nil)
        #expect(rules.rules.count == GroupRules.defaults.rules.count + 2)
        #expect(Array(rules.rules.dropFirst(2)) == GroupRules.defaults.rules)
        #expect(try Data(contentsOf: url) == Data(file.utf8))

        let c = Classifier(rules: rules, currentUID: ClassifierTests.me)
        #expect(c.ownGroup(proc(1, 0, "my-agent")) == .agents)
        #expect(c.ownGroup(proc(2, 0, "claude")) == .ide)
        #expect(c.ownGroup(proc(3, 0, "gopls")) == .goBuilds)
    }

    @Test func reportFolding() {
        #expect(WorkloadGroup.browsers.reportGroup == .everydayApps)
        #expect(WorkloadGroup.communication.reportGroup == .everydayApps)
        #expect(WorkloadGroup.other.reportGroup == .everydayApps)
        #expect(WorkloadGroup.goBuilds.displayName == "Go builds & tests")
        #expect(ReportGroup.everydayApps.displayName == "Everyday apps")
    }
}
