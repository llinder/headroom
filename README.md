# headroom

A lightweight, native macOS monitor that answers one question: is this laptop
big enough for the work being run on it?

Engineers increasingly run many things at once: several AI coding agents,
parallel Go builds and test suites, Docker image builds and local Kubernetes
clusters. headroom is a background recorder plus a terminal view that:

1. **Records**, continuously and without gaps, how often CPU, memory and disk
   are the limit on the machine, broken down by workload (containers, builds,
   agents) instead of by raw process.
2. **Produces evidence** from that record: a short PDF report a non-technical
   reader can act on, ending in a concrete recommended spec.

It also works as a daily-use monitor: a live terminal dashboard and a status-line
segment for AI coding agents. It tracks agent sessions, measures what each one
costs the machine, and reports how many agents the machine can carry at once.

Native Swift, Apple frameworks only, no third-party dependencies, no network
use. Requires macOS 15 or later on Apple Silicon and Swift 6.1 or later. It also
runs on Linux, with a few differences: see [Linux](#linux).

## What `headroom top` looks like

An illustrative frame (the numbers are made up):

```
 headroom ── Apple M3 · 8 cores · 16 GB · 494 GB ──────────────────── recording ● 41d, 0 gaps
 CPU     ▁▂▅█▇▆▃▂▅██▇  72%   saturated 1.4h today
 Memory  ███████████░░ 13.5/16 GB   pressure WARN  memory-limited 3.2h today
 Swap    ████████████░ 8.2 GB
 Disk    ███████████░░ 425/494 GB
 ── by workload ──────────────────────────────────────────────────── CPU ── Mem ──
 Containers & Kind                                                    31%    6.8G
 AI agents                                                            22%    3.1G
 Go builds & tests                                                    14%    1.2G
 Browsers                                                              4%    2.4G
```

Keys: `q` quits, `g` toggles groups and processes, `a` toggles the agents pane,
`l` toggles the leftovers pane (see [Abandoned containers](#abandoned-containers)).

## Install

```sh
make install
```

This builds the release binaries, copies `headroom` and `headroomd` to
`~/.local/bin`, writes the LaunchAgent
`~/Library/LaunchAgents/io.github.llinder.headroom.plist` (`RunAtLoad`,
`KeepAlive`, background process type, low-priority I/O) and starts it. Running it
again upgrades in place. Add `~/.local/bin` to your `PATH` to run `headroom`
directly.

### Agent hooks

```sh
headroom install --agents
```

Does everything `make install` does, then adds two hooks:

- `SessionStart`, which runs `headroom agent-hook <claude|codex>`;
- `PreToolUse` on `Bash`, which runs `headroom agent-hook pretool <claude|codex>`
  (see [Advice for agents](#advice-for-agents)),

to:

- `~/.claude/settings.json` (Claude Code), and
- `~/.codex/hooks.json` (Codex). Codex asks you to approve the new hooks the first
  time it runs.

It also registers the [MCP server](#mcp-server) with the `claude` and `codex`
CLIs, when they are on your `PATH`.

`install` copies the binaries from the directory of the `headroom` you run, and it
doesn't build anything: run `make install` first, or `swift build -c release` and
then `.build/release/headroom install --agents`.

A file is only touched if its directory already exists. The hook is merged in
next to your existing hooks, and nothing is added twice. Before changing a file
it saves a copy next to it as `<name>.headroom-backup-<unix time>` with the
original permissions. A file that can't be parsed is reported and left
unchanged. It **never** touches `statusLine`.

The `SessionStart` hook only adds labels (session id, model) to agent runs. Runs
are detected from the process tree, so tracking works without it. Both hooks
always exit 0 and never fail an agent's action.

### Prebuilt binaries

Each `vX.Y.Z` [release](https://github.com/llinder/headroom/releases) has
`headroom-X.Y.Z-macos-arm64.tar.gz`, `headroom-X.Y.Z-linux-arm64.tar.gz` and
`headroom-X.Y.Z-linux-amd64.tar.gz`, each holding just `headroom` and `headroomd`,
and a `SHA256SUMS` file covering them.

The macOS binaries are neither signed nor notarized. If you downloaded the
archive with a browser, Gatekeeper refuses to run them until you remove the
quarantine flag, so the `xattr` line below comes before `./headroom install`,
which would copy the flag along with the binaries. Skip it on Linux, or if you
downloaded with `curl` or `gh`, which set no flag.

Check, unpack and install:

```sh
grep headroom-X.Y.Z-macos-arm64.tar.gz SHA256SUMS | shasum -a 256 -c   # sha256sum -c on Linux
tar -xzf headroom-X.Y.Z-macos-arm64.tar.gz
xattr -d com.apple.quarantine headroom headroomd 2>/dev/null || true   # macOS, browser downloads only
./headroom install
```

The Linux binaries run on Ubuntu 24.04 or later (glibc 2.38+) with the
libraries [Requirements](#requirements) lists, and need no Swift toolchain.

## Linux

The recorder, `top`, `status`, the status line, the agent hooks, leftovers and
the MCP server work on Linux as they do on macOS. The PDF `report` needs macOS
(see [Differences](#differences-from-macos)). It is developed on Ubuntu 24.04 on
arm64.

### Requirements

- **To build:** Swift 6.1 or later (a swift.org toolchain or the official
  `swift:*-noble` image) and the SQLite headers (`apt install libsqlite3-dev`).
- **To run:** glibc, `libstdc++6`, `libgcc-s1` and `libsqlite3-0`. Every Ubuntu
  has the first three, but minimal images and containers can lack
  `libsqlite3-0`, so on Ubuntu 24.04 or later install the packages with
  `sudo apt install libstdc++6 libgcc-s1 libsqlite3-0` (a no-op for any already
  there). The prebuilt binaries need Ubuntu 24.04 or later (glibc 2.38+); a
  binary you build needs at least the glibc of the machine that built it.
  `make build` links the Swift runtime and Foundation into the binaries
  (`--static-swift-stdlib`), so the machine that runs them needs no Swift
  toolchain. Only the C++ runtime, which Foundation's Unicode support uses, stays
  a shared library. The binaries are about
  75 MB each, mostly Unicode data; loading the runtime as shared libraries
  instead would cost about 4 ms at every start, most of the status line's 5 ms
  budget.
- **A systemd user manager** (`systemctl --user` works in your session) to keep
  the recorder running. Ordinary logins on Ubuntu have one; containers usually
  don't.
- **Pressure stall information** (`/proc/pressure`, kernel 4.20 or later, on by
  default in Ubuntu) for the memory and CPU pressure levels. Without it, memory
  pressure falls back to available memory.

### Install

```sh
make install                                  # recorder only
make build && .build/release/headroom install --agents   # recorder and agent hooks
```

`install` copies `headroom` and `headroomd` to `~/.local/bin`, writes the
systemd user unit `~/.config/systemd/user/headroomd.service`, then runs
`systemctl --user daemon-reload`, `enable` and `restart`. When the user
manager itself was started with `XDG_CONFIG_HOME` (through pam_env or a
`user@.service` drop-in), the unit goes under `$XDG_CONFIG_HOME/systemd/user/`
instead. `install` asks the manager which of these directories it reads units
from (`systemctl --user show -p UnitPath`), so an `XDG_CONFIG_HOME` exported
only in your shell profile, or set through `environment.d` or
`import-environment`, doesn't move the unit: none of those reach the manager's
unit search path. If the manager reads neither, `install` says so and installs
nothing. A copy of the unit left in the other place is removed, except when no
manager answers (for example after `su -`): then the unit is written to
`~/.config/systemd/user/`, nothing else is touched, and `install` asks you to
run it again from a session where `systemctl --user` works. Running `install`
again upgrades in place. `--agents` adds the same hooks and MCP registration as on
macOS (see [Agent hooks](#agent-hooks)), pointing at `~/.local/bin/headroom`.
The binaries are self-contained, so you can also build on one machine, copy the
two files to another of the same architecture, and run `./headroom install`
there.

A user manager stops when your last session ends, and the recorder with it.
On a machine you reach over ssh that is every time you log out, so `install`
says when linger is off. Turn it on once:

```sh
loginctl enable-linger "$USER"    # may need sudo
```

When no user manager answers (in a container, or `systemctl` is missing),
`install` still writes the binaries and the unit, says the recorder isn't
running and exits 1, without installing hooks. Enable linger, then run
`systemctl --user enable --now headroomd.service`.

### The systemd unit

```ini
[Unit]
Description=headroom recorder
Documentation=https://github.com/llinder/headroom

[Service]
Type=exec
ExecStart="/home/you/.local/bin/headroomd"
Environment="HEADROOM_ROOT=/home/you/.local/share/headroom"
Restart=always
RestartSec=10
Nice=10
IOSchedulingClass=idle

[Install]
WantedBy=default.target
```

`Type=exec` makes `systemctl restart` fail, and `install` with it, when the
binary can't be started. `Restart=always` with a 10 s delay stands in for launchd's `KeepAlive`, and
`Nice=10` with the idle I/O class for its background process type and
low-priority I/O. The recorder logs to the journal, each line with its syslog
priority, so you can filter by level:

```sh
systemctl --user status headroomd
journalctl --user -u headroomd -p warning
systemctl --user restart headroomd     # after editing groups.json or config.json
```

The recorder doesn't read your shell profile. To point it at a Docker engine
through `DOCKER_HOST`, run
`systemctl --user set-environment DOCKER_HOST=unix:///path/to/docker.sock` and
restart it. To reach `/var/run/docker.sock` you must be in the `docker` group.

Data lives in `~/.local/share/headroom/` (`$XDG_DATA_HOME/headroom` when that is
set) instead of `~/Library/Application Support/headroom/`; `HEADROOM_ROOT` still
overrides it. The systemd user manager doesn't read your shell profile, so
`install` writes the directory it resolved into the unit as `HEADROOM_ROOT`.
If you change `XDG_DATA_HOME` or `HEADROOM_ROOT` later, run `install` again.

### Differences from macOS

| | macOS | Linux |
| --- | --- | --- |
| Memory pressure | the kernel's memory-pressure level | PSI: **warn** when some task stalled on memory for at least 10% of the last 10 s (`some avg10 >= 10`), **critical** when every non-idle task did (`full avg10 >= 10`). Without PSI: under 10% of RAM available is warn, under 5% critical |
| CPU saturated | busy or load average past the configured limit | the same, plus CPU pressure `some avg10 >= 80`. Load average on Linux also counts tasks waiting on I/O |
| Memory breakdown | app, wired, compressed | used is total minus `MemAvailable`, as `free` reports it; wired is unreclaimable kernel memory (slab, stacks, page tables); compressed is zswap |
| Battery | IOKit power sources | `/sys/class/power_supply`. VMs and servers have no battery, and the status line drops the battery segment |
| Thermal | thermal state | always nominal: Linux has no portable throttling signal |
| Sleep and gaps | power notifications | `CLOCK_BOOTTIME` against `CLOCK_MONOTONIC` every 2 s. A suspend is a sleep. A wall clock stepped forward by 10 s or more, or a VM paused for 10 s or more, is recorded as a gap |
| Processes | libproc | `/proc`. Disk I/O is attributed only to your own processes, because other users' `/proc/<pid>/io` is unreadable. Processes inside Docker, Kind, Podman or LXC containers count as **containers** (by cgroup); kernel threads count as system. A process is known by its pid and start time, counted from the first boot time seen after boot, which is kept in `$XDG_RUNTIME_DIR/headroom-boot` so a stepped clock doesn't rename every process. The price: after the clock is stepped forward (including timesyncd's first sync on a machine whose clock was behind at boot), the agent ages in `headroom top` read high by the size of the step until the next boot |
| Built-in groups | macOS apps | Linux names: `dockerd`, `containerd-shim*`, `kind`, `podman`, `qemu-*`; `claude`, `codex` and their npm installs; VS Code and Cursor servers; Chrome, Chromium, Firefox, Brave; Slack, Zoom, Teams, Discord. The remainder is called "Linux system" |
| Crash and jetsam reports | scanned | not available |
| `report` | PDF | needs PDFKit: `headroom report` on Linux prints the exact commands, with your data directory's path in them. Take a copy with `sqlite3 <data directory>/headroom.db ".backup $HOME/headroom-copy-<id>.db"` (a plain copy can miss data the recorder hasn't checkpointed; never back up onto `headroom.db` in the data directory, which is the live database). Put the copy on a Mac as `headroom.db` in a folder of its own, and run `HEADROOM_ROOT=<that folder> headroom report --machine <id>` there |

### Uninstall on Linux

```sh
headroom uninstall
```

Disables and stops the unit, deletes the unit file (from `~/.config/systemd/user/`
and from under any `XDG_CONFIG_HOME` that `systemctl --user show-environment` or your shell has) and both
binaries, reloads the user manager, and removes the hooks and MCP registration as on macOS. Your data in
`~/.local/share/headroom/` is kept. Linger is left as it is; run
`loginctl disable-linger "$USER"` if you turned it on only for headroom.

## Advice for agents

The `PreToolUse` hook gives an agent a short hint before it runs a shell command,
when the machine is under pressure. It is **advice only**: the hook never allows,
denies or changes a command, always exits 0, and prints nothing except the hint
as `hookSpecificOutput.additionalContext`.

It speaks up when the recorder's live state is fresh (under 60 s old) and any of
these holds:

- memory pressure is critical;
- swap is growing by at least 256 MB/min (`agents.swapGrowthBytesPerMin` in
  `config.json`; a value of 0 or less turns this trigger off);
- abandoned containers hold at least 1 GB.

The hint depends on the command. It suggests, for example, `go test -p 2` over a
whole-module run, one build target at a time, or not starting another container
or Kind cluster. When there are leftovers, it adds how many and how much memory
they hold, and points to `headroom leftovers`. It never suggests `prune` or
`compose down -v`.

It is throttled per session and per subagent: at most one hint every 5 minutes
(`agents.adviceMinutes`). Commands count as heavy by their prefix
(`agents.heavyCommands`, which replaces the built-in list when set). The hook also
notes when an agent runs `docker`, `kubectl`, `kind` or `helm`, without storing the
command, so [leftover detection](#abandoned-containers) knows which agent session
started a container.

## Abandoned containers

Containers keep running after the work that started them is over, and hold memory
nobody is using. The recorder checks every 5 minutes while an agent session is
running, memory pressure is raised or something is flagged, and once when it
starts; otherwise it leaves the Docker VM alone. It looks at Docker engines
reachable through the contexts in `~/.docker/contexts`, `/var/run/docker.sock`
and a `unix://` `DOCKER_HOST`. It groups running containers into items: a Kind
cluster, a Compose project, a Testcontainers session, or a single container.

`DOCKER_HOST` is read from the recorder's own environment. The recorder runs under
launchd, so a variable exported in your shell profile doesn't reach it; set it with
`launchctl setenv DOCKER_HOST unix:///path/to/docker.sock` and restart the recorder.
That engine has no Docker context, so its cleanup commands set the variable instead:
`DOCKER_HOST='unix:///path/to/docker.sock' docker rm -f …`.

An item is flagged as a **leftover** when the agent session that started it is
done, meaning it exited, or it has had no activity for 60 awake minutes
(`leftovers.afterMinutes`), or when it was started by a test run whose
Testcontainers reaper is gone. An item that no agent owns is flagged after 24
hours (`leftovers.unownedAfterHours`). headroom never stops or removes anything. It
shows the commands to do it yourself.

```sh
headroom leftovers [--json] [--kept]
```

lists the leftovers with their memory, age, cleanup commands and a `keep:` line
with the command that stops flagging them. `--json` prints the items as a JSON array,
and `--kept` also lists the items that are not flagged because they are kept or
ignored. With both, the JSON is an object, `{"items": [...], "kept": [...]}`. `headroom status` shows the engines found and when they were last
checked, `headroom top` shows a leftovers pane with `l`, and the
[status line](#status-line) shows a count.

### Keeping a container

Label a container with `io.github.llinder.headroom.lifetime` to say how long it
should live:

| Value | Meaning |
|---|---|
| `keep` | never flagged |
| `temporary` | flagged once its owner has been idle for 5 minutes |
| `<N>m`, `<N>h`, `<N>d` | flagged once it is older than that |

```yaml
services:
  db:
    image: postgres:16
    labels:
      io.github.llinder.headroom.lifetime: keep
  scratch:
    image: alpine:3
    labels:
      io.github.llinder.headroom.lifetime: 4h
```

For a Compose project the shortest lifetime among its containers applies, and
`keep` wins over everything. To keep something you can't label, such as a Kind
cluster, use the keep list:

```sh
headroom keep kind:dev              # a Kind cluster
headroom keep compose:myapp         # a Compose project
headroom keep myapp-db --for 7d     # a single container, for 7 days
headroom keeps                      # list the keep list
headroom unkeep myapp-db
```

The key is `kind:<cluster>`, `compose:<project>` or a container name. `--for`
takes `<N>m`, `<N>h` or `<N>d`; without it the entry never expires. The keep
list is `keeps.json` in the data directory, and it takes precedence over labels.

### Built-in ignores

These are never flagged: BuildKit builders (`moby/buildkit`), local registries
(`registry:*`, `kind-registry`), the Testcontainers reaper, Kubernetes pods, and
Testcontainers containers with `org.testcontainers.reuse.enable=true`. Add your own
in `config.json`; each key is a list of patterns (`*` wildcards). `labels` takes
`key` or `key=value`.

```json
{
  "leftovers": {
    "afterMinutes": 60,
    "unownedAfterHours": 24,
    "ignore": { "names": ["myapp-db"], "images": ["registry:*"], "labels": [] }
  }
}
```

Container, project and cluster names are kept in `leftovers.json` and
`keeps.json` only. They never go into the database or a report.

## MCP server

```sh
headroom mcp
```

Runs a read-only [MCP](https://modelcontextprotocol.io) server on stdio, so an
agent can ask about the machine. `headroom install --agents` registers it as
`headroom` with the `claude` and `codex` CLIs when they are on your `PATH`
(`headroom uninstall` removes it). To register it by hand:

```sh
claude mcp add --scope user headroom -- ~/.local/bin/headroom mcp
codex mcp add headroom -- ~/.local/bin/headroom mcp
```

Tools:

- `current_status`: live CPU, memory, swap and pressure; today's time at a limit;
  the busiest workload groups and processes; running agent sessions; and
  leftover containers with their cleanup commands. Before the recorder has written
  any history, it still returns the live values and leftovers, with a note that
  the rest is left out.
- `query_metric`: `metric` (`cpuBusy`, `load1`, `memUsed`, `memApp`,
  `memCompressed`, `swapUsed`, `memDemand`, `ssdWrite`, `diskFree`,
  `activeAgents`), `from`, optional `to` (default now) and `resolution`
  (`minute`, `hour` or `auto`, the default). It returns avg, max and p95, at most
  500 points.
- `explain_slowdown`: `at` and optional `windowMinutes` (1 to 1440, default 30).
  It returns what limited the machine around that moment, peak demand, the
  biggest workload groups, agent sessions, leftovers and events.

Times are ISO 8601 (local time when there is no offset), `YYYY-MM-DD`, `now`, or
relative: `-30m`, `-2h`, `-1d`.

The server only reads the database and the state files. It writes nothing and
starts nothing.

**Privacy note:** tool output goes to your agent, and so to its model provider.
That includes process names and, in `current_status`, the names of leftover
containers and their cleanup commands. If that is a problem, don't register the
server (or run `claude mcp remove headroom` / `codex mcp remove headroom`).

## Status line

`headroom statusline` prints one line from a small state file the recorder keeps
current, without opening the database:

```
mem 83% ⚠ swap 8G · cpu 46% · disk 425G · bat 68% ⚡ · 2 agents · ⚑ 2 leftovers · 3.4 GB
```

Memory turns amber at pressure warn and red at critical (`--no-color` turns
colour off). If the recorder isn't running (the file is older than 60 s) it
prints `headroom: off`, or nothing with `--quiet`. It never reads stdin and
always exits 0.

The battery segment (`{battery}`) shows the charge, with `⚡` while charging below 100%.
On battery power it turns amber at 20% and red at 10%; on AC or while charging
it stays plain. A Mac without a battery has no battery segment, and neither
does a recorder older than the status line until `headroom install` updates
both.

The `⚑` segment only appears while there are abandoned containers
(`{leftovers}`: count and memory held; the memory is left out until it has
been read). Options:
`--format "{mem} {swap} · {cpu} · {disk} · {battery} · {agents} · {leftovers}"`
(this is the default; segments are separated by ` · ` and an empty one is
dropped), `--no-color`, `--quiet`.

`headroom install --agents` prints these snippets, which you add yourself:

- ccstatusline: a custom command widget running
  `~/.local/bin/headroom statusline`
- Claude Code: `"statusLine": {"type":"command","command":"~/.local/bin/headroom statusline"}`
  (use the absolute path the installer prints)

## Shell hook

```sh
headroom hook zsh >> ~/.zshrc
```

Records commands that take **30 seconds or more**, to show how long you wait on
builds and tests. It records the **command name only** (the basename of the
executable) and the duration, never arguments. Leading `NAME=value` assignments
and redirections are skipped, because they can carry secrets, and the recorder
rejects names with characters outside `[A-Za-z0-9._+-]` or longer than 64
characters. The recording runs in the background after your command finishes.
Reports show only totals per workload group.

## Report

```sh
headroom report [--since YYYY-MM-DD] [--until YYYY-MM-DD] [--machine ID] [--out FILE.pdf]
```

- `--since` and `--until` are local calendar days and both are **inclusive**
  (`--until 2026-11-14` includes all of the 14th). The default is the last 30
  days ending today.
- `--machine` takes a machine id prefix; the default is this machine.
- `--out` defaults to `headroom-report-YYYY-MM-DD.pdf` in the current
  directory.

The PDF is US Letter, rendered natively, with wording from deterministic rules
(no LLM, no network):

- **Page 1, the decision:** how much of the awake time was recorded, three
  plain-language verdicts (memory, processor, storage), how many AI agents the
  machine handles at once, and a recommended spec with a line of reasoning for
  each part. With no workday in the range there are no verdicts and no spec.
- **Page 2, the picture:** daily max and p95 for memory, processor and disk,
  with the machine's limit as a red line and your tags as markers, plus time
  limited by number of concurrent agents.
- **Page 3, the comparison** (only when there's something to compare): a
  reference workload from `baseline.json` and earlier machines in the same
  database.
- **Appendix:** per-workload totals, agent run totals, drive writes (a yearly
  projection needs at least 7 days of data), thermal, jetsam and hang counts,
  the method and thresholds, the workday definition, and the recorder's own
  footprint.

## Other commands

- `headroom status` shows recorder health, the machine, days recorded, coverage
  of awake time and gaps, database size, the recorder's own average CPU and
  peak memory over the last 24 h, which agent hook events are installed
  (`agent hooks: SessionStart, PreToolUse`, with a hint to run
  `headroom install --agents` when the advice hook is missing), and the Docker
  engines checked for leftovers (`docker no engines found` when a check found none).
- `headroom tag "<note>"` adds a timestamped note that appears as a marker on the
  report charts. Use `--` first if the text starts with dashes.
- `headroom top` is the live terminal view shown above (also the default when you
  run `headroom` with no arguments). Piped, it prints a single frame.
- `headroom leftovers`, `keep`, `unkeep`, `keeps` and `mcp` are described above.
- `headroom version`, `headroom help`.

## Configuration

Everything lives in `~/Library/Application Support/headroom/`. Set
`HEADROOM_ROOT` to use another directory. All files are optional and an invalid
one is ignored with a warning, never overwritten.

| File | Purpose |
|---|---|
| `headroom.db` | the SQLite database (written only by the recorder) |
| `config.json` | thresholds, with the defaults below |
| `groups.json` | your own workload rules, matched before the built-in ones (never written by headroom) |
| `tiers.json` | the configurations a recommendation rounds up to |
| `baseline.json` | an optional reference workload for the comparison page |
| `keeps.json` | the keep list, written by `headroom keep` |
| `leftovers.json` | the current leftovers, written by the recorder |

**`config.json`** defaults (any key you omit keeps its default):

```json
{
  "limits": {
    "cpuSaturatedFraction": 0.90,
    "loadPerCoreMultiplier": 2.0,
    "heavySwapFractionOfRAM": 0.25,
    "diskTightFraction": 0.10,
    "diskTightMinBytes": 50000000000,
    "memoryLimitedDayMinSeconds": 900
  },
  "workdayMinAwakeSeconds": 7200,
  "agentActiveCoreFraction": 0.05,
  "capacityMaxLimitedShare": 0.05,
  "capacityMinSecondsPerLevel": 3600,
  "capacityMinTotalSeconds": 18000,
  "agents": {
    "adviceMinutes": 5,
    "swapGrowthBytesPerMin": 268435456
  },
  "leftovers": { "afterMinutes": 60, "unownedAfterHours": 24 }
}
```

(`agents.heavyCommands` and `leftovers.ignore` are also read from here; see
[Advice for agents](#advice-for-agents) and [Abandoned containers](#abandoned-containers).)

A workday is a day with at least 2 hours awake. CPU is saturated at 90% total
or a 1-minute load of 2x the core count. A run counts as active when its process
tree uses at least 5% of a core (or its non-agent members, such as builds, are
working). Agent capacity is the largest N where every level up to N has at least
1 hour of samples and is limited under 5% of the time.

Workload rules map process names (with `*` wildcards) and executable path
prefixes to workload groups. A process's own rule wins; otherwise it takes the
group of its nearest classified ancestor, so `go test` run by an agent counts as
Go builds.

**`groups.json`** is optional and holds only your own rules. They are matched
before the built-in ones, so a rule there wins over a default, and the defaults
still cover everything else. The recorder and the agent hook read the same
file. headroom never writes it; an invalid file is ignored with a warning.
The recorder reads it at start, so restart it after editing
(`launchctl kickstart -k gui/$(id -u)/io.github.llinder.headroom`).

```json
{
  "rules": [
    { "group": "agents", "names": ["my-agent"], "pathPrefixes": [] },
    { "group": "ide", "names": [], "pathPrefixes": ["/Applications/Nova.app/"] }
  ]
}
```

Groups are `containers`, `go`, `agents`, `ide`, `browsers`, `communication`,
`system` and `other`. Built-in rules:

| Group | Matches |
|---|---|
| `containers` | Virtualization.framework VMs, `vfkit`, `qemu-*`, Docker Desktop, Colima, `limactl`, OrbStack |
| `go` | `go`, `compile`, `link`, `asm`, `cgo`, `vet`, `*.test`, `golangci-lint`, `gopls` |
| `agents` | `claude`, `codex`, and processes under `~/.claude/`, `~/.local/share/claude/` or the npm installs of Claude Code and Codex |
| `ide` | GoLand, IntelliJ, VS Code and helpers, Zed, Xcode |
| `browsers` | Chrome, Arc, Safari, WebKit, Firefox |
| `communication` | Slack, Zoom, Teams |

Everything else falls into `system` or `other`. In reports, browsers,
communication and other are folded into **Everyday apps**.

**`tiers.json`** defaults (memory in binary GB, storage in decimal GB, as Apple
sells them):

```json
{
  "memoryGB": [16, 24, 32, 36, 48, 64, 96, 128],
  "cores": [8, 10, 12, 14, 16],
  "storageGB": [512, 1000, 2000, 4000, 8000]
}
```

The recommendation rounds up to these: memory is the 95th percentile of daily
peak demand plus 25%; cores step up when the processor is saturated for more
than 30 minutes on a typical workday; storage is used space plus 12 months of
growth plus 20%.

**`baseline.json`** describes a reference workload measured elsewhere, so page 3
can show it next to this machine. See
[`examples/baseline.example.json`](examples/baseline.example.json) (made-up
numbers). Fields: `label`, `cores`, `memoryGB` (required), and optionally
`cpuP95`, `peakMemoryUsedGB`, `cacheGB`, `diskUsedGB`, `concurrentAgents`,
`source`.

## Privacy

headroom records what the machine is doing, never what the person is doing.

- It never records window titles, URLs, document names, keystrokes, input idle
  time, focused-app time or command arguments: nothing that describes what the
  person is doing as opposed to what the machine is doing.
- Reports show workload groups, never individual process names. The top
  processes are kept briefly for `headroom top` and `headroom status` only and
  never appear in a report.
- Reports never contain repository or directory names. Those are never stored.
  `headroom top` reads an agent's directory name live and keeps it in memory.
- Hang and jetsam events store no file names. Shell commands are recorded as a
  name and a duration only.
- Container, project and cluster names stay in two local files and never reach
  the database or a report.
- All data stays on the machine. headroom makes no network calls (it only talks to
  local Docker sockets), sends no telemetry and uses no LLM. It runs as your user,
  without root. The one way data leaves is through your own agent, if you register
  the MCP server (see its privacy note).

## Footprint

The recorder must never become part of the load it measures. Its budget is at
most 0.1% of one core on average and 15 MB resident. Measured on an Apple M3
during development: about 0.06% of one core and about 5 MB. Run `headroom status`
for live figures from your own machine (the recorder records its own usage, and
the report appendix includes it), and `make bench` to run the budget tests.

The status line and the agent hook finish in single-digit milliseconds, almost
all of it process launch.

## Development

```sh
make test      # swift test: the default suite
make bench     # wall-clock budget tests (reader speed, sampling pass, status line, hook); run on an idle machine
make build     # release build only
```

CI (`.github/workflows/ci.yml`) builds, tests and runs the bench on macOS arm64
and on Linux arm64 and amd64, for every pull request and push to `main`. A bench
miss on a shared runner shows as a warning and doesn't fail the build.

To release, set `HeadroomVersion.current` in `Sources/HeadroomCore/Version.swift`
(the one place the version lives; `headroom --version` prints it) and merge. Wait
for CI to pass on that merge commit in main: the release runs no tests, and a
pending CI run on main is cancelled by the next push, so check that run itself.
Then push the tag `vX.Y.Z` on that commit. `.github/workflows/release.yml` builds
the three archives, fails if `headroom --version` doesn't match the tag, and
publishes them with `SHA256SUMS` as a GitHub release.

## Uninstall

```sh
headroom uninstall
```

Stops and removes the LaunchAgent, deletes `headroom` and `headroomd` from
`~/.local/bin`, and removes only headroom's own hook entries from
`~/.claude/settings.json` and `~/.codex/hooks.json` (saving a backup first), and
unregisters the MCP server. Your data in `~/Library/Application Support/headroom/` is kept; delete that directory
to remove the history. Remove the `headroom hook zsh` lines from `~/.zshrc` and any
status-line setting you added by hand.

To go back to an earlier version, run `headroom uninstall` with the current binary
first, then install the older one. The 0.1 `headroom uninstall` doesn't know the
`PreToolUse` advice hook and would leave it in your agent settings.

## License

MIT
