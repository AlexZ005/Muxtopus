---
title: A Mac as a lanes host
parent: Scheduled windows
nav_order: 4
---
{% raw %}
# A Mac as a lanes host

A Mac can run lanes for another machine the same way a [pc host](pc-host.md#lanes-on-the-pc-host) does. It runs its own tmux, Claude Code and a watchdog under muxtopus installed there. This machine stays the one scheduler: when an entry for the Mac comes due, it hands the entry over, and every pass it brings back the Mac's status, tree, token ledger and handover files.

```ini
# ~/.config/muxtopus/hosts.conf on the machine that hands lanes out
[mac1]
ssh = mac1                  # an ~/.ssh/config alias, or user@192.0.2.20
lanes = 2                   # lanes it may run at once
e2e_slots = 0               # no pc slots: see "What a Mac host does not do"
```

An entry goes there with `host: mac1`, or with `MUXTOPUS_LANE_HOST=mac1` for every entry that names no host ([schedules](schedules.md#the-header-field-by-field)).

## What is different on a Mac, and what muxtopus does about it

| on a Mac | what muxtopus does |
|---|---|
| bash 3.2 and the BSD tools (`sed -i`, `date -d`, `stat -c`, `find -printf` mean other things or nothing) | `profile.sh` puts Homebrew's GNU tools and bash first on `PATH`, so every script means on a Mac what it means on Linux. A script started by bash 3.2 is run again once under Homebrew's bash |
| no `/proc` | each pass the watchdog builds a small `/proc` of its own (`muxproc.py`): the process tree, each process's arguments, a dev server's folder, uptime and memory, in the Linux format. Its readers do not change |
| no systemd | `claude-watchdog.sh --install` writes a launchd agent (`~/Library/LaunchAgents/muxtopus.claude-watchdog.plist`). launchd starts it at login and again if it exits. Without a login at the screen it is loaded in the user domain |
| an ssh command runs in zsh with `PATH=/usr/bin:/bin:/usr/sbin:/sbin` | a block in `~/.zshenv`, which zsh reads for every shell, puts Homebrew and `~/.local/bin` first. The machine handing out lanes runs its muxtopus commands for a Mac inside `bash -c`, because zsh cannot source `profile.sh` |
| tmux starts a lane's claude directly, with no shell, so it would see only the tmux server's environment | on a Mac whose login shell is zsh, a lane starts as `zsh -c 'exec "$@"' claude …`. zsh reads `~/.zshenv` as it does for every shell, so whatever the account sets there for its programs reaches the lane |
| `HOME` is `/Users/<name>`, not `/home/<name>` | the handing machine asks each host for its OS, arch and `HOME` once a day (`~/.local/state/claude-watchdog/hosts/<host>/probe`). Paths under this machine's `HOME` in a handed-over entry, such as its `cwd:` and the handover paths its text names, are rewritten to the Mac's `HOME`. The handover folder syncs to the Mac's own copy of it. A Linux host with the same `HOME` gets exactly what it got before |

A brief file in the handover folder is synced as it is, byte for byte. In a brief for a lane that may run on another host, write paths as `~/...`.

## Setting it up

On the Mac, as the account the lanes will run as:

1. An administrator installs the Xcode Command Line Tools and [Homebrew](https://brew.sh) once.
2. `bash lib/mac-host-setup.sh` from a muxtopus checkout. It installs `bash coreutils findutils gnu-sed grep gawk gnu-tar flock rsync tmux jq node` with Homebrew and adds the `PATH` block to `~/.zshenv`. Then it checks what an ssh command will find. `--check` only reports what is missing. The `rsync` that macOS ships cannot do what the handover sync asks of it, so Homebrew's is needed.
3. Install muxtopus at the **same path relative to `HOME`** as on the handing machine (for example `~/.code/scripts` on both), then run `./install.sh --no-watchdog`. On a Mac it fetches its own Python as it does on Linux.
4. In `~/.config/muxtopus/config` there, set `MUXTOPUS_HOME` to the same place relative to `HOME` as on the handing machine, and set `WATCHDOG_REPORT=off`. The handing machine does the reporting.
5. Sign Claude Code in there, and **run `claude` once at a terminal**, so that its first-run screens (the text style, the security notes) are behind it. A Claude Code signed in some other way still shows them on its first start. The launcher never answers them: an entry that meets them is marked `error`, with a log line that says so, and nothing is pasted. Accept `bypassPermissions` once if lanes use it, as for a [pc host](pc-host.md#lanes-on-the-pc-host).
6. `claude-watchdog.sh --install` (the launchd agent, armed), then `muxtopus -d` so its tmux session exists.

On the handing machine, add the `[mac1]` section to `hosts.conf`. `claude-watchdog.sh --health` then shows a second line for the host:

```
# host=mac1 lanes=2 sessions=1 status=20s old
#   mac1: up, Darwin arm64, 58 of 64 GB free, lanes 1 of 2 in use, claude signed in (claude -p ok, 8m ago); bash 5.3.20 tmux 3.8 node 26.13.1 claude 2.1.332 git 2.54.0 rsync 3.5.2 flock 0.4.0 python3 3.9.6
```

Each lane host gets that line, a pc host too: whether it answers, its OS and arch, free memory, lanes in use, whether claude there is signed in, and the tools the lanes need. A missing tool reads `-`. "Signed in" is the exit code of a one-word `claude -p` on the smallest model, run the way a lane runs there. Only the exit code is kept, for an hour, in `~/.cache/muxtopus-auth` on the host, so `--health` costs one small request an hour at most. It prints no reply, no account and no credential.

## What a Mac host does not do

- **pc slots.** A pc slot runs a test in the same folders on both machines and refuses a host whose `HOME` differs. A Mac's always does. Keep `e2e_slots = 0`. A lane on the Mac runs its e2e through the Mac's own `e2e-slot`.
- **Its own dashboard's machine panels.** The dashboard's CPU, memory and temperature panels read Linux's `/proc` and `/sys`, so on the Mac they are empty. Its lanes are watched from the handing machine's dashboard, where they appear with a HOST column.
- **Wake or night logic.** muxtopus treats a host that does not answer as asleep: its entries wait and nothing is retried more than once a minute. A Mac that is always on simply always answers.
{% endraw %}
