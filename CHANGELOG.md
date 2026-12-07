# Changelog

What a user of muxtopus would notice, one entry per release, newest first.
Each entry is assembled from the `changes/*.md` fragments the lanes wrote;
how that is done is [docs/releasing.md](docs/releasing.md).

## v5.17.0 — 2026-12-07

A minor release: new settings and commands, nothing renamed or removed. New: `MUXTOPUS_E2E_REMOTE_ONLY`, `MUXTOPUS_NOTIFY_DISK` (with `WATCHDOG_DISK_PATH`, `WATCHDOG_DISK_MIN_GB`), `e2e-pause`, `mux-stuck`, `mux-done retry`, `e2e-slot` load guard and run log, `lane_env`, `watch_units` and `inputs:` in the host and schedule files, and lane-dev on macOS.

### e2e-slot
#### e2e-slot: a machine can be remote-only

- New setting `MUXTOPUS_E2E_REMOTE_ONLY=on`: every end-to-end run on this machine waits for a remote or pc slot, so a script that forgets `--remote-only` cannot start browsers locally. Off by default.
- `E2E_REMOTE_ONLY=1` no longer breaks a pc slot (its far side refused to run).

#### e2e-slot: `--remote-only` waits for a remote or pc slot instead of being refused

- `e2e-slot --remote-only` (or `E2E_REMOTE_ONLY=1`) takes a remote or pc slot and never a local one. With all of them busy it now queues, prints one `waiting for a pc slot (n ahead)` line, and runs when its turn comes. Before, it took a local slot, and a lane's own "no local" guard then refused the run (`LOCAL-SLOT-REFUSED`, rc 97).
- After `--wait` it exits 75 and says no remote or pc slot came free. A pc host that refuses the run (rc 76) is dropped and the run keeps its place in the queue. With no remote or pc slot configured it refuses at once (rc 2).
- The queue is first come, first served. A sibling that re-books the moment a slot frees no longer takes it from a run already waiting. Runs that allow local are unchanged, except that they take a local slot rather than a remote one that a queued remote-only run is waiting for.
- A run's remote or pc slot is free as soon as the run ends. Before, it stayed held for up to 3 seconds afterwards.

### notifications
#### notifications: a free-disk alert for each host

- New `MUXTOPUS_NOTIFY_DISK` (off by default). When on, the watchdog on a host tells the phone once when the free space on `WATCHDOG_DISK_PATH` (default `/`) falls under `WATCHDOG_DISK_MIN_GB` (default 150), and says "cleared" once it is back over. Every host runs its own watchdog, so each one watches its own disk and names itself in the title.
- The three are ordinary settings: `muxtopus -c` lists them.

### e2e
#### e2e: a busy GPU PC is not handed another run (load guard)

- `e2e-slot` asks a remote or pc host how busy it is before handing it a run: a pc host's loadavg over its threads (`lib/e2e-pc.sh load`), a remote server's CPU % (`cpu_pct` and `threads` in `pw-remote-server`'s `/json`; Windows has no loadavg). Over `MUXTOPUS_E2E_LOAD_MAX` (default `0.8` of the threads, `off` or `0` = no guard; `E2E_LOAD_MAX` for one run) the host is skipped for a minute: the run takes another slot or waits, and one `WARN` line in the run log says why. A server that does not report its load is never held back.

#### e2e: pause the GPU PC with one flag file (`e2e-pause`)

- New `e2e-pause on [--for 1h|3h|until-resume | --until EPOCH] [--by owner|gaming]`, `off`, `stop`, `status [--json]`. It writes one flag file, `~/.local/state/muxtopus/e2e-4090-pause` (`E2E_PAUSE_FILE` moves it): `until=<epoch, 0 = until resumed>`, `by=`, `stop=`. A tool of your own can write the same three lines.
- While the flag is in force `e2e-slot` hands out no remote slot and no pc slot; a run waits for a local slot within its `--wait`. Runs already going finish; `e2e-pause stop` (or `stop=` newer than their start) ends them cleanly with TERM.
- The pause ends by itself at `until`. Every change is a `WARN` line in `e2e-runs.tsv` (`4090 paused by owner until 21:00`, `4090 resumed`). `e2e-pause` copies the flag to each `MUXTOPUS_E2E_PC` host so `e2e-slot` there obeys it too (best effort).

#### e2e: a run log, a WSL host alias, and CIDR for the browser server

- `e2e-slot` appends one line per run to `~/.local/state/muxtopus/e2e-runs.tsv`: when, how long, machine, lane (tmux window), slot letter, kind (`local`, `remote`, `pc`), where, GPU choice, exit code, command head. A `WARN` line says a configured remote or pc host did not answer, and that the run went local because of it. The file rotates by size.
- A remote entry `wsl-host:PORT` is the Windows host of a WSL guest, found from the guest's default gateway at each start, so a restart that changes its address no longer drops a lane off the GPU.
- `pw-remote-server --allow` takes IPv4 CIDR ranges (`172.16.0.0/12`) next to single addresses.

### e2e-pause
#### e2e-pause: a lane's pause names the lane; status reads every pc host

- `e2e-pause on` run by a lane now writes `by=<lane slug>` (from `MUXTOPUS_SLUG`, or the tmux window when it has a handover STATUS file) instead of `by=owner`, and prints the `by=` it used. Only a shell that is not a lane writes `owner`. `--by` accepts any slug as well as `owner` and `gaming`.
- `e2e-pause status` (and `--json`, which gains a `hosts` list) also reads the pause flag on each `MUXTOPUS_E2E_PC` host and names the host, who paused and until when; a host that does not answer is listed as not reachable.

### handover.sh
#### handover.sh done moves only its own handover

- `handover.sh done <slug>` moves the STATUS (and answered QUESTIONS) of that exact slug and nothing else. The built-in integrate step no longer tells its window to also close its orchestrator's handover: that instruction had moved an open orchestrator handover into done/ while the orchestrator was still running. Delete `templates/integrate.md` and re-run `setup-schedules.py` to pick up the fixed text (an edited template is never overwritten).

### lane-dev
#### lane-dev runs on macOS

- lane-dev runs on macOS: `start`, `stop`, `status` and the idle watcher work there as on Linux, using `lsof` for the port and perl for the server's own session where there is no `setsid`.
- A dev server started inside an `e2e-slot` run on macOS no longer keeps that slot locked after the run ends: it now closes the descriptors it inherits there too.
- On macOS a request that opens and closes between two of the watcher's polls is not seen as use; an open connection, a test run or another `lane-dev start` is.

#### lane-dev, e2e-slot: a port held by another folder's server is refused, not reused

- `e2e-slot --dev <dir> <port>` no longer runs the suite against whatever server already listens on the port: it asks `lane-dev start`, which reuses the server only when it serves that same folder and otherwise fails the run with one line saying the server on the port is not that folder's.
- `lane-dev start` on a port held by something it did not start now says so plainly, names the folder that server runs in when it can tell, and exits 3.
- The watchdog reports a lane that sits idle at its prompt for over an hour with a background shell still running, and any `e2e-slot` wait over an hour, instead of treating "1 shell still running" as busy.

### watchdog
#### watchdog: a lane that checkpointed at its context cap is reported, not nudged

- A lane whose handover says `CHECKPOINT for relaunch` is never typed into, not even "checkpoint and stop": its parent hears `checkpoint <slug>` once (the phone, when it has no parent), so it can be relaunched in a fresh window. Before, the stall nudge woke it and it went on in the oversized context it had stopped to leave.
- The lost-notification nudge (`WATCHDOG_DONE_NUDGE`) leaves such a lane alone too; its marker stays for the fresh window.
- Any other lane is nudged and reported exactly as before.

#### watchdog: extra environment for every lane a host launches

- `hosts.conf` takes `lane_env = NAME=value ...` and `lane_env_optout = <phrase>` per host: `[local]` for this machine's lanes, `[<host>]` for the lanes handed to that host. A brief with the phrase on a line of its own launches without them. Use it to start lanes that do not push with a code host CLI's config folder pointed at an empty one.
- A missing `*_DIR` / `*_HOME` folder is created empty (700); a `*_CONFIG_DIR` that is not empty is a warning in the log. A restored lane comes back with the environment it was launched with.
- `claude-watchdog.sh --check <entry>` now shows the entry's host and its lane env, and why (the opt-out phrase found or not).
- A host whose muxtopus cannot apply `lane_env` is not handed lanes while its section has one: the entry is held with a note to update muxtopus there.

#### watchdog: a lost run is retried as often as you say, with a pause

- `WATCHDOG_LOST_RUN_RETRIES` (default 2) is how many times a lane is asked to requeue one lost `mux-done run`, and `WATCHDOG_LOST_RUN_COOLDOWN` (default 30) the minutes between two asks. The defaults are what the watchdog did before; a run that dies on a cold start or a model download can now get a third ask, and `0` asks nothing and tells the parent at once.
- Every ask is logged, and `mux-done list` prints the attempts under the lost run: when, which ask of how many, which loss of the label.
- `mux-done retry <label>` requeues a lost run by hand -- the same command in the same folder, the lost count carried. It refuses a label that is running or was never lost.

#### watchdog: work in progress is committed before a lane is told to checkpoint

- When the budget's hard line tells a lane to checkpoint, the watchdog first commits what is in the lane's worktree as `wip: <slug> checkpoint`, on the lane's own branch; a lane that stopped at its context cap gets the same commit once. A lane that runs out before it can answer has lost nothing.
- It never pushes, and it never commits on a default branch, a `release/*` branch, a detached HEAD or in the middle of a merge or rebase; a clean tree is left alone.
- It refuses, and stages nothing, when an untracked file that is not ignored looks like a secret (`.env*`, `certs/`, `*.key`, `*.pem`, `*token*`, `*npmrc*`, `id_*`); the log names the pattern, never the content. An ignored `.env` does not stop it. The log says what it did or why not.
- `WATCHDOG_WIP_COMMIT=off` turns it off.

#### watchdog: a lane at its context cap is not nudged to continue

- A lane at its context cap is told to checkpoint and stop, never to continue: when its handover carries a `CHECKPOINT` line among its last few lines (a trailing note after it is fine), the stalled-lane nudge and the lost-notification nudge send "checkpoint and stop" instead of "continue your brief".
- The same holds when the `CHECKPOINT` line is in the first few lines of the handover (title or a bare top line); the word deep inside ordinary log text still does not count.
- Only the exact phrase `CHECKPOINT for relaunch` (case-sensitive) marks a lane at its cap; a note such as "no checkpoint yet" or the word in ordinary prose no longer does.

#### watchdog: a systemd unit that keeps failing is reported

- `watch_units` in `hosts.conf` (per host, and `[local]` for this machine) names systemd user units to watch; when one has failed `WATCHDOG_REPORT_UNIT_FAILS` (4) runs in a row, the watchdog reports a `unit` line with the host, how long, the last success and the run's last error -- to the window in `WATCHDOG_REPORT_UNIT_PARENT`, or the phone.
- `--health` lists it too, and the line says when a run is under way, so a unit that was just fixed does not read as still broken.

### schedules
#### schedules: a brief declares the files it needs, and the orchestrator has an address

- A schedule entry may list `inputs:` -- paths relative to `~/.code`. Right before the launch they are tested on the machine that will run the lane (a `host:` entry's host is asked before the hand-over); if one is missing the lane is not started. The entry reads `blocked: inputs missing: ...` in the dashboard, the orchestrator is told once, and it launches on the first pass that finds them all.
- `claude-watchdog.sh --sync-inputs <entry>` copies a `host:` entry's inputs to its host when you ask. Nothing is copied on its own.
- A security or private tree (`sec-*`, `.private-sec*`, a security lane's handover) is never an input: `mux-lint schedule` fails on it, the entry is stalled, and `--sync-inputs` refuses it -- by name, inside a listed folder and through a link.
- `mux-send orchestrator <text>` types into this machine's orchestrator window, set once per machine with `MUXTOPUS_ORCHESTRATOR` (`claude:2`, or `<host>/claude:2` for an orchestrator on another machine). A lane handed to another machine no longer reaches whichever window happens to be number 2 there. The lane template tells every lane to use it.

#### schedules
#### schedules: three fixes to holds and `after:` chains

- A usage reading older than `WATCHDOG_USAGE_STALE` is blind for the week too: a host whose usage probe kept failing no longer holds every launch on a six-day-old week=100%. A host on the same account can set `usage = controller` in its `hosts.conf` section; the controller then pushes its reading with the status sync, and the host uses it whenever it is fresher than its own.
- `after:` follows the lane the schedule launched (or its handover), not any window with the same name. An unrelated open window named like the dependency no longer holds a chain, and `--check` warns when a pending entry's slug is an open window's name.
- A lane handed to another host is not counted as finished until its handover is done, and the hand-off copy keeps `after:`, so the host that launches checks the chain again right before it does. A hold that lifts no longer starts a whole chain at once.

### dashboard
#### dashboard: a pending entry says what it is waiting for and how long one like it takes

- In the schedules view a pending entry held by `after:` reads `waiting for: <lane>` on its own row (two lanes named, more counted), not only in the line for the entry under the cursor.
- An entry that has not finished reads `usually ~40 min` when at least three finished entries with the same template and model exist: the median of their run times. Fewer than three, or an entry with neither a template nor a model, shows no figure.

### lanes
#### lanes no longer stall unseen

- A window sitting at a question menu now reads `asking` after 15 minutes instead of `idle`. The orchestrator (or the lane's parent window) is told once, with the question's first line, and the phone once after an hour. Nothing is typed into a menu: `mux-send` refuses it.
- A lane that stopped at its context cap with a `resume here (rN)` line in its handover is relaunched: a `-rN` schedule entry is written and the old window closed. `relaunch: off` in an entry opts out, `WATCHDOG_RELAUNCH=off` turns it off, and after 8 times it asks you instead.
- An entry whose host takes no lanes is now refused as you write it, naming the hosts that do. `lanes = 0` under `[local]` in `hosts.conf` says this machine takes none.
- New command `mux-stuck`: one table of blocked, held, asking and stalled lanes, with the reason. Run `install.sh` once to link it.

## v5.16.0 — 2026-11-29

A minor release: accounts without a 5-hour limit. New: the `session_limit` and `other_limits` keys in `usage.tsv`, `session_limit` in the budget verdict, `claude-usage.sh --session-limit`, two keys in `--json`. Nothing renamed, nothing removed; an account that still has the 5-hour limit sees exactly what it saw before.

### usage
#### usage: accounts without a 5-hour limit

- an account whose `/usage` panel has no 5-hour (session) block -- only the week, and "Other limits ... aren't shown for this sign-in" -- is read correctly instead of failing every read with "no usage panel appeared"; the old figures no longer sit in the cache going stale
- the dashboard header, the budget view, the schedules view and the phone's `/status` say `5-hour: no limit` for such an account (never `0%`), the week as before, and `other limits not shown` when the model's week is hidden
- nothing is held, wound down, waited for or called `stalled` on a session budget the account does not have: an `at: reset` entry is due at once; the week's limit and pace still hold launches
- it is judged on every read and per account, both ways: when an account loses or regains the limit, `usage.log` gets one `LIMIT CHANGE` line and the phone one message (`MUXTOPUS_NOTIFY_LIMIT`)
- `claude-usage.sh --session-limit`, `--json` (`"session_limit": "5h" | "none"`, `"other_limits"`) and `--brief` carry it; `usage.tsv` and the budget verdict gain a `session_limit` key
- accounts that still have the 5-hour limit see exactly what they saw before

## v5.15.0 — 2026-11-28

A minor release: a Mac can be a lanes host. New: `lib/mac-host-setup.sh`, the launchd agent, `muxhosts.py sync --far-root`, a second `--health` line per lane host. Two fixes to lanes on another host. Nothing renamed, nothing removed; a Linux host with this machine's `HOME` is sent exactly what it was before.

### lane hosts
#### lane hosts: lanes on a Mac

- A Mac can be a lanes host, like a pc host: `hosts.conf` gets a section with `lanes =`, and entries with that `host:` open their windows there. `docs/mac-host.md` covers setup, and `lib/mac-host-setup.sh` installs what it needs.
- On macOS the watchdog runs as a launchd agent (`claude-watchdog.sh --install`), reads a `/proc` it builds itself each pass, and runs on Homebrew's bash and GNU tools, which `profile.sh` puts first.
- A host whose `HOME` is not this machine's (a Mac's `/Users/<name>`) gets entries and the handover folder with their paths rewritten to its `HOME`. A Linux host with the same `HOME` gets exactly what it got before.
- `--health` adds a line under each lane host: whether it answers, OS/arch, free memory, lanes in use, whether claude there is signed in (a one-word `claude -p`, at most once an hour, only its exit code kept), and its tool versions.
- On a Mac a lane starts through the account's zsh, so what `~/.zshenv` sets reaches it.
- Fixed: a claude still on its first-run screens was taken for ready, and the entry read `launched` with nothing pasted. It is now marked `error`, with a log line saying to run `claude` once on that machine.
- Fixed: a lane handed to another host without a `parent:` had its window and pane recorded in the wrong columns of the tree.
- `install.sh` fetches its standalone Python on macOS too.

## v5.14.0 — 2026-11-03

A minor release: two new settings (`MUXTOPUS_E2E_REMOTE_GPU`, `MUXTOPUS_E2E_GPU_ALL`) and one fix to pc slots. Nothing renamed, nothing removed.

### e2e-slot
#### e2e-slot: WebGPU on a Windows browser host

- New setting `MUXTOPUS_E2E_REMOTE_GPU` (`keep`, the default, or `d3d11`; `E2E_REMOTE_GPU` for one run). With `d3d11`, a remote slot sends a test's `--use-angle=vulkan` as `--use-angle=d3d11` and drops the `Vulkan` feature. On a Windows browser host the Vulkan flags gave WebGL but no WebGPU adapter; d3d11 gives both. A launch that asks for no GPU is not changed.
- `pw-remote-server.cjs` running on Windows now makes the same change itself, so a redeployed host needs no setting on the client.
- On a Windows host the d3d11 mapping also turns off DXC (`--disable-dawn-features=use_dxc`), so WebGPU tests get a working device, not just an adapter

#### e2e-slot: a whole battery on the host's GPU

- New setting `MUXTOPUS_E2E_GPU_ALL` (`off`, the default, or `on`; `E2E_GPU_ALL` for one run). With `on`, a remote or pc slot gives a browser launch that names no GPU path the host's GPU instead of SwiftShader. On a PC with an RTX-class card nine suites took 5 minutes instead of 16, and the VM's CPU fell from about 60 % to about 6 %, so the same host can carry more slots.
- A launch that names `--use-angle=`, `--use-gl=` or `--disable-gpu` keeps what it named, so a suite that needs software GL can stay on it.
- `docs/pc-host.md` now says that a distro does not come back by itself after `wsl --shutdown`.

#### e2e-slot: a file input no longer blocks the pc slot for later runs

- A pc slot that mirrored a single file (a scene file inside a scenes checkout) made that file's folders on the host without the `.muxtopus-mirror` marker. A later run whose input was a folder in that tree was then refused as "a folder of this machine's own", and it waited for a slower slot every time. The folders a mirror makes now carry the marker on the topmost one, for file and folder inputs alike. A folder that was already on the host is still never marked, and still refused.
- A run whose input the host refuses goes to another slot and names the folder. That is what it always did; the docs said the run would use the host's copy instead, and they now say what happens.
- `docs/pc-host.md` says how to clear a folder an older version left unmarked: `touch <folder>/.muxtopus-mirror` on the host.

## v5.13.0 — 2026-10-26

A minor release: one new setting (`WATCHDOG_LOST_RUN_NUDGE`, on by default) and two new `mux-done` options (`run --detach`, `stop`). Nothing renamed, nothing removed.

### lanes
#### lanes: a run the low-memory reaper stopped is noticed, and its lane asked to requeue it

- Claude Code stops an idle session's background shells when memory is critically low, and tells the agent not to start them again until asked; a `mux-done run` stopped that way used to leave nothing behind. Now it is a **lost run**: the watchdog types the lane one line asking it to requeue the same command (with the command), once more after 30 minutes, and tells the lane's parent when the same label is lost twice (`WATCHDOG_LOST_RUN_NUDGE`, default on). `claude-watchdog.sh --health` lists it as `e2e job lost: <slug> <label>`, and the window's TAGS read `lost`
- `mux-done list` says which runs are running and which are lost; `mux-done ack <label>` clears a run you stopped on purpose
- `mux-done run --detach <label> -- <command>` runs the command out of the background shell's reach, so the reaper cannot stop it; the shell still prints its output and exits with its code, and `mux-done stop <label>` stops it

## v5.12.1 — 2026-10-24

A patch release: one fix to `mux-send`, nothing renamed, nothing new to set.

### lanes
#### lanes: mux-send into a busy window

- `mux-send` into a window that is mid-turn no longer reports the line as unsent: Claude Code queues it ("Press up to edit queued messages"), and mux-send now says it was queued and exits 0; it reads the input box between the last two rule lines, not the last prompt mark on screen

## v5.12.0 — 2026-10-24

A minor release: three new commands (`mux-done`, `mux-send`, `mux-lint`), one new setting (`WATCHDOG_DONE_NUDGE`)
and one new `e2e-slot` option. Nothing renamed, nothing removed.

### lanes
#### lanes: long runs that wake their lane, a send that checks, pre-flight on write

- `mux-done run <label> -- <command>` leaves one summary line when a long run ends; if the lane's task notification is lost, the watchdog types that line into the window once it has been idle since the run ended (`WATCHDOG_DONE_NUDGE`, default 5 minutes, `off`)
- `mux-send <window> <text>` types into a Claude window the way that works — the text, then Enter on its own, then a look — and presses Enter again while the text is still in the box; exit 1 if it stays unsent
- writing a schedule entry or `profile.sh` from a session now checks it on the spot (`mux-lint`, run by the PostToolUse hook): an entry that starts with a YAML `---` line is fixed instead of silently never launching, and a comment on a `KEY=` line or a syntax error is said in the same turn; the watchdog also drops that `---` line from an entry nobody linted
- `e2e-slot --pc-first SECS` waits for a pc slot before taking one on this machine, and stops waiting the moment the pc host is found asleep

## v5.11.2 — 2026-10-23

A patch release: two fixes to `e2e-slot`, nothing renamed, nothing new to set.

### e2e slots

#### e2e slots: two fixes

- **A pc slot no longer forwards this machine's slot choice.** `E2E_SLOTS`, `E2E_SLOT_LOCK`, `E2E_PREFER`, `E2E_REMOTE` and `E2E_PC` are no longer sent with a run. The pc host's own `e2e-slot` read them and warned that it had no `hosts.conf`. With `E2E_SLOT_LOCK` set, it would also have taken its local slot outside the lock files its own lanes share.
- **`e2e-slot --help` prints its usage.** It used to take a slot and run `--help` as the command (exit 127). On a machine with pc slots, that run went to the pc.

## v5.11.1 — 2026-10-23

A patch release: one fix, nothing renamed, nothing new to set.

### schedules

#### schedules: the Bypass Permissions warning is no longer taken for a prompt

- A lane launched with `permission-mode: bypassPermissions` on a machine that has not yet accepted that mode (a new lane host, typically) meets Claude Code's one-time warning first. The launcher took its menu cursor for the prompt and pasted the body into it, and the paste's Enter chose `No, exit`. The window vanished and the entry said `launched`. Now the warning is left unanswered and nothing is pasted. The entry is marked `error`, and the log says to accept the mode once in that window. Accepting it stays the owner's call. A restored window that meets the warning is logged the same way.

## v5.11.0 — 2026-10-23

A minor release: a new schedule header (`host:`), a new setting (`MUXTOPUS_LANE_HOST`), a new `hosts.conf` key (`lanes`), a HOST column in `--status`, `--health` and the dashboard, and a new state file (`tokens-by-lane.jsonl`). Nothing a user's own files name is renamed or moved. Without `lanes =` in `hosts.conf`, every lane runs here exactly as before, and the new columns do not appear.

### lanes on another host

#### a second lane host: lanes on the pc host

- **A schedule entry can run on another machine.** `host: pc` in its header, or `MUXTOPUS_LANE_HOST=pc` for every entry without one. `MUXTOPUS_LANE_HOST=pc:held` sends entries there only while this machine's memory guard holds launches. This watchdog stays the one scheduler: when the entry is due, it hands it to the pc host's watchdog, which opens the window there with the same templates, flags and footer. A host's `lanes = N` in `hosts.conf` caps how many run there. While the host does not answer, its entries wait and say why.
- **The pc host's lanes are seen here.** The dashboard's claude table lists them with a HOST column, which appears only while there are any. `claude-watchdog.sh --status` lists them with a HOST column, and `--health` names each host and its lanes. Their stalls, prompts, limits and finished windows are reported to their parent wherever the parent runs, as `stalled 57-x (pc claude:4): …`.
- **One handover folder on both machines.** It is synced every pass, and `handover.sh done` on either machine moves the file into `done/` on both. Nothing is deleted without a record of the last sync. Only this machine connects to the other one; the pc host holds no key to this machine.
- **Token use by lane, for every host.** `~/.local/state/claude-watchdog/tokens-by-lane.jsonl` gets one line per day, host and lane, `{date, host, slug, roadmap, spent, cached}`. It is built from each machine's own deduplicated stats ledger and rewritten every five minutes.

## v5.10.0 — 2026-10-23

A minor release: one new setting (`MUXTOPUS_E2E_PC`), a new local file (`~/.config/muxtopus/hosts.conf`, read only when a setting names a host), two new environment variables a caller may set (`E2E_PC_ENV`, `E2E_PC_INPUTS`) and new files under `lib/`. Nothing a user's own files name is renamed or moved, and with `MUXTOPUS_E2E_PC` unset `e2e-slot` behaves exactly as before. Two fixes ride along: a comment in `profile.sh`'s defaults no longer takes every script down, and a lane problem is no longer re-reported every few passes.

### e2e slots, the repository, fixes

#### e2e slots: pc slots, where the whole run happens on another machine

- `MUXTOPUS_E2E_PC=pc` adds **pc slots**: the run's tree is mirrored to a host you reach by ssh (a WSL2 distro on a Windows PC, or any Linux box), and its `node_modules`, the dev server, the test and the browser all run there. The output streams back, and every file the run wrote (evidence, screenshots, `/tmp`) is copied back to the same path. Nothing in a lane's command changes. Measured on a Steam Deck against a desktop PC, the Deck kept about 25 MB for a run that takes 1.4–2.9 GB locally, and the suites that a remote slot made slower (many small page calls over WiFi) got faster.
- **Hosts are named in `~/.config/muxtopus/hosts.conf`**, which is never in the repository. A setting names a host (`pc`), and only that file holds its address, user and key.
- `node_modules` there is built once per lockfile hash (`npm ci`), and every later tree with the same lockfile gets a hard-linked copy. The dev server is started on the same port with `lane-dev` and kept warm by its idle timer, or stopped after the run with `--dev`.
- A pc slot is tried first while `MUXTOPUS_E2E_PREFER` is `remote`. `--local` never takes one, and `--exclusive` does not hold them. A host that does not answer is skipped. A run the host cannot take (its tree is a checkout of that machine's own, the port is taken there) goes to another slot and says why. Ctrl-C or a `timeout` stops the run over there too.
- On a WSL2 host, a test that asks for a GPU (`--use-angle=vulkan`) gets the PC's card through Mesa's d3d12 driver instead of a silent CPU rasteriser (`gpu = auto` in `hosts.conf`).
- Credentials in the environment are not sent (`*TOKEN*`, `*SECRET*`, `*PASSWORD*`, `GH_*` and the like). `E2E_PC_ENV` names one to send anyway. The manual page *A PC as a second host* has the whole list.
- `lib/pc-host-setup.ps1` (Windows) and `lib/pc-host-setup.sh` (Linux) set a host up. On Windows that is a new distro of its own (your other distros are not touched), sshd that takes a key only, a keep-alive task, a port proxy, and a firewall rule for one address. `-Uninstall` removes them.

#### the published repository: no private addresses

- The manual's examples now use documentation addresses (`192.0.2.10`, `198.51.100.7`) and neutral paths. A test fails CI on a LAN address, a MAC address or a home folder in any tracked file. A local `~/.config/muxtopus/private-words` file adds your own names to what it looks for.

#### fixes

- **A comment on a default's line in `profile.sh` no longer takes everything down.** `WATCHDOG_REPORT_E2E_MIN=600   # a note` turned every word of the note into a "key", and the watchdog crash-looped while every `e2e-slot` and `handover.sh` failed with it. The key list now ignores comments and keeps only `NAME=value` lines.
- **A lane problem is reported once per `WATCHDOG_REPORT_REPEAT_MIN`, even if a pass misses it.** One pass that did not see a problem (an e2e holder the process walk missed) used to drop its key, so the next sighting was "new" and was sent again. A five-hour e2e hold reached its parent six times in 40 minutes. A reported key now stays for one repeat interval after it was last sent.

## v5.9.0 — 2026-10-23

A minor release: two new settings (`MUXTOPUS_E2E_REMOTE`, `MUXTOPUS_E2E_PREFER`), a new `e2e-slot` flag (`--local`) and three new files under `lib/` that another machine runs. Nothing a user's own files name is renamed or moved, and with `MUXTOPUS_E2E_REMOTE` unset `e2e-slot` behaves exactly as before.

### e2e slots

#### e2e-slot: remote slots, whose browser runs on another machine

- `MUXTOPUS_E2E_REMOTE="host:port,..."` adds one e2e slot per entry (named after the local ones: D, E, …). The test, its node and its dev server stay on this machine; only Chromium runs on the other one, so a remote run costs this machine almost no memory. No test changes: e2e-slot puts a small shim in `NODE_OPTIONS` that turns Playwright's `chromium.launch()` into a connect, and tunnels the dev server's `localhost` (and every name `/etc/hosts` points at this machine) back here.
- A remote slot is handed out only when its host answers; a sleeping or unplugged host is skipped and the run takes a local slot as before. If the host stops answering after that, the browser is launched here instead, with one line saying so.
- `MUXTOPUS_E2E_PREFER` (`remote`, the default, or `local`) is which kind a run tries first. `--local` never leaves the machine; `--exclusive` implies it and holds the remote slots too.
- The other machine runs `lib/pw-remote-server.cjs` (Node only): one port for every Playwright version the lanes use, each version's own `run-server` behind it. It refuses launch options that would run a program there. The port has no password, so firewall it to the test machine. The manual's *Remote e2e slots* page has the setup, and `lib/pw-remote-setup.ps1` does it on Windows: one folder, one firewall rule, one scheduled task, and `-Uninstall`.

## v5.8.2 — 2026-10-23

A patch release of three fixes the theprototype orchestrator ran into overnight: a lane restarted fresh after a usage limit lost the remote control its owner had turned on by hand, a release installed under a running watchdog kept running the old code until someone reloaded it, and `--health` printed shell errors for an e2e run with a multi-line command. Nothing new to configure, nothing renamed.

### Watchdog and dashboard

#### watchdog: a fresh resume keeps the remote control the old window had

- When a lane over `WATCHDOG_BUDGET_FRESH_CTX` resumes fresh from its handover after a limit, its old window is closed, and a `/rc` turned on there by hand went with it: the new window started without remote control. Now, when the old session has remote control on (Claude Code's `sessions/<pid>.json` carries a `bridgeSessionId`), the `<slug>-resume.md` entry says `rc: on` and the new window gets `/rc`. An `rc:` in the original entry still wins, `rc: off` included.

#### watchdog, dashboard: a newly installed release is picked up without a reload

- However a release is installed — `muxtopus update`, `get.sh`, `install.sh` or a `git pull` — each running watchdog notices `VERSION` change and reloads onto it one pass later, logging `reloading: muxtopus <old> -> <new> installed`. A script that does not parse yet (an install still being written) is waited out. The dashboard presses R for you after a minute with no key, on the main view with nothing open.

#### watchdog: `--health` no longer prints "integer expected"

- An e2e run whose command is a multi-line script (`e2e-slot -- bash -c '…'`) was read as one slot holder per line of its script, and every line after the first had no held time. It is one row now. A holder that no window owns shows `-` for its window instead of a slice of its command line.

## v5.8.1 — 2026-10-23

A patch release, one fix to v5.8.0's reports to the parent, found while installing it.

### Watchdog

#### A report never lands in a window that only inherited its parent's pane id

- After a tmux server restart, pane ids start again from `%0`, and the tree can still name a parent by a pane id that now belongs to some other lane's window. The watchdog now types a report into the parent only when that pane's window is still the parent's; otherwise it treats the parent as gone and the phone hears instead.

## v5.8.0 — 2026-10-23

This release makes a lane that has silently stopped somebody's problem within minutes. With eight lanes running unattended, three sat 20-30 minutes at an empty prompt after Claude Code compacted them while idle and their background job's notification never came; finished lanes kept their windows and held queued entries behind them; and `stranded` only said so after two hours, on a dashboard nobody watches at night. A lane now reads `stalled` after fifteen minutes, and the watchdog types one line about it into the window that spawned it — an orchestrator that can act — or tells the phone when there is none.

A minor release: a new window state (`stalled`), seven new settings (`WATCHDOG_STALL_MIN`, `WATCHDOG_REPORT`, `WATCHDOG_REPORT_REPEAT_MIN`, `WATCHDOG_REPORT_E2E_MIN`, `WATCHDOG_REPORT_MEM_MIN`, `WATCHDOG_NUDGE_STALLED`, `WATCHDOG_CLOSE_FINISHED`), a new state file (`reports`) and a new option, `claude-watchdog.sh --health`. The two settings that act on a window — the nudge and the close — are off by default. Nothing is renamed or moved.

### Watchdog

#### A stalled lane is reported to the window that spawned it, within minutes

- New window state **`stalled`**: a lane idle at its own prompt for `WATCHDOG_STALL_MIN` (15) minutes with an open handover and nothing running for it — no tool shell, no "N shells" in Claude Code's footer. A lane waiting on its own background job still reads `background`. `stranded` is the same lane at two hours.
- **Reports to the parent.** Once a pass the watchdog types one line into the window that spawned each lane (its parent in the tree) naming what is wrong: stalled or stranded, waiting at a prompt, a limit that reset without a resume, finished with its window open, an e2e slot held past `WATCHDOG_REPORT_E2E_MIN` (300 min), entries held by the memory guard past `WATCHDOG_REPORT_MEM_MIN` (30 min). Said once, repeated at most every `WATCHDOG_REPORT_REPEAT_MIN` (60). Never typed into a parent at a prompt, at a limit or opted out, nor while disarmed; then — or with no parent — the phone hears it instead. `WATCHDOG_REPORT=on | notify-only | off`.
- `claude-watchdog.sh --health` prints the same verdicts once, sends nothing, and exits 1 while anything is wrong.
- Opt-in: `WATCHDOG_NUDGE_STALLED=on` sends a stalled lane one "your job has ended, read its log and continue" line per stall; `WATCHDOG_CLOSE_FINISHED=<minutes>` closes a finished window under the sweep's closure rule.
- A finished lane (handover in `done/`) no longer counts toward the budget cap of working windows, even while its pane still reads working.
- dashboard: `stalled` is drawn red; **esc ▸ Settings ▸ Reports ▸** holds every knob above. The orchestrator template now says what to do with a `MUXTOPUS watchdog` line.

## v5.7.0 — 2026-10-07

This release says what a window is actually doing. A window used to be `working`, `idle` or `stranded`, and `idle` hid most of what mattered: a lane whose tests were still running in the background, a lane waiting for CI, a lane that had finished, one stopped at a checkpoint, and one that died on an API error. A background test run even went `stranded` after two hours. Each now has a state of its own. A new TAGS column shows everything true at the same time, such as an e2e slot held or waited for, a dev server the lane owns, or the limit that stopped it.

A minor release: new states and a new column in `status.tsv` (appended, so older readers keep working), and a new setting (`MUXTOPUS_NOTIFY_TAGS`). `limited` now reads "limit hit" on screen; the state's name is unchanged. Nothing a user's own files name is renamed or moved.

### Dashboard

#### One state, and tags for everything else

- A window used to be `working`, `idle` or `stranded`, and `idle` hid most of what mattered. It now reads one of:
  - `background`: the turn ended, but its tests, CI watch or poller still run. Such a lane is never marked `stranded`.
  - `handed off`: stopped at a checkpoint with an open handover.
  - `orchestrating`: idle on purpose while its lanes are pending.
  - `done`: its handover is in `done/`, so the window is safe to close.
  - `error`: the turn ended on an API error.
  - `paused`: the watchdog cooled it down before the limit.
  - `queued`: waiting for its resume wave.
- `limited` now reads **limit hit**: the window stopped abruptly at the banner.
- A new **TAGS** column beside STATE shows everything true at the same time, comma separated:
  - `e2e` / `e2e-wait`: holding an e2e slot, or waiting for one;
  - `test`, `ci`, `sleep`, `job:<script>`: what a background job is doing;
  - `serve:<port>`: a dev server the lane owns;
  - `session` / `week` / `model`: which limit stopped it;
  - `asking`: an unanswered question;
  - the lane's priority class;
  - `compacting`.

  Hide the column and the first tag is shown after the state. The phone's `/windows` lists the tags too.
- A new opt-in alert, `MUXTOPUS_NOTIFY_TAGS` (Settings ▸ Notifications), tells you when a lane has waited over 30 minutes for an e2e slot, or when a finished lane still has its dev server running.

## v5.6.0 — 2026-10-07

This release stops a crowd of lanes from spending the whole session budget in a quarter of an hour. On a Max 5x account, nineteen lanes started together after a reset and used 61% of the 5-hour window in about fifteen minutes. Every one of them then stopped at the limit, and resuming them re-read every context uncached. A launch that would overspend the account now waits and says why. After a reset, stopped windows come back a few at a time, most important first. Windows stopped by the weekly or a model limit are now recognised and restarted; they used to look idle.

A minor release: there are new settings (`WATCHDOG_BUDGET` and the `WATCHDOG_BUDGET_*` knobs, `MUXTOPUS_E2E_SLOTS`), a new schedule header (`priority:`), a new state file (`budget`), a new dashboard screen (`b`) and new watchdog commands (`--budget`, `--budget-reset-spent`). Nothing a user's own files name is renamed or moved.

**Upgrading changes behaviour:** the guard is on by default. If you used a manual weekly reset this week, it counts as a week already spent, so launches other than `priority: release` may be held until the week resets. `claude-watchdog.sh --budget` shows what each class would get. `WATCHDOG_BUDGET=off` turns the guard off.

### Watchdog

#### A budget guard for parallel lanes

- A schedule entry that would overspend the account is now **held**, the way the memory guard holds one on a full machine. It is held past a cap of working windows, past a session line, when it could not reach a checkpoint before the budget runs out, or when the week is ahead of its pace. It launches by itself once nothing is in the way, and `held: budget -- …` says what it is waiting for.
- The numbers come from your plan, read from the account's `rateLimitTier`: Pro, Max 5x, Max 20x or Team/Enterprise. Every one is adjustable in esc ▸ Settings ▸ Budget ▸. The Max 5x defaults were measured: a working lane costs about 8 % of the 5-hour window an hour, and a fresh lane's first fifteen minutes about 3.5 %.
- `priority: release | p1 | ops | p2` in an entry decides who goes first. p2 is held and asked to checkpoint ten points earlier, release ten points later. When only some may start, release starts first. A release entry is never held by the week's pace.
- A manual weekly reset (the claude.ai button) counts as a week already spent, so the week cannot end on Tuesday twice. It is read from the usage log; `claude-watchdog.sh --budget-reset-spent` records one the log missed.
- After a reset, stopped windows come back in **waves** (two every ten minutes on Max 5x), release first, instead of all at once.
- A stopped window with more than 250 000 tokens of context and an open handover is restarted **fresh** from its handover (`<slug>-resume.md`, written for you) instead of re-reading the whole conversation. The old window is closed once the new one is up.
- Windows stopped by the **weekly** limit, a **model** limit, or a turn that ended saying the limit was reached used to read as `idle` and were never restarted. They now read `limited` and are resumed when the limit lifts, including early, after a manual reset.
- `b` on the dashboard shows the budget:
  - the session estimate and when it runs out;
  - the week against its pace;
  - every window that is running, limited, queued, paused or held, with its class.
  `claude-watchdog.sh --budget` prints the same.
- `e2e-slot` takes `MUXTOPUS_E2E_SLOTS` runs at once (still 2 by default).

## v5.5.1 — 2026-10-04

This release makes a restore quiet. Restoring windows after a lost tmux server, including after a reboot, used to paste a `carry on` line into every resumed Claude session. Each session took that line as an instruction and started working, mostly on windows that had been idle or stalled. One nine-window restore after a reboot spent 9% of the account's session limit. A restored window now comes back at its prompt and waits for you.

A patch release: no command, setting or file changes; a restore just stops typing.

### Restore

#### A restored window comes back idle

- `muxtopus --restore` (and `WATCHDOG_RESTORE=auto`) no longer pastes
  `[muxtopus] restored …; carry on` into every resumed window. Each session
  comes back at its prompt, where it stopped, and does nothing until you type.
- Why: that line is a prompt. After a reboot every restored session took it as
  an instruction and started working, including windows that had been idle or
  stalled for days. One nine-window restore spent 9% of the account's session
  limit that way.

## v5.5.0 — 2026-10-02

This release stops muxtopus from opening windows into a machine that has no memory left. On a 29 GB machine, twelve lanes each left a dev server running and swap filled. The scheduler kept launching anyway, and each new window made things worse. While memory is low, a due entry now waits and says why. It launches by itself once memory recovers. The release also adds `lane-dev`, a dev server that stops itself when nothing uses it, and `e2e-slot --dev`, which keeps one up for a single e2e run.

A minor release: there are new settings (`WATCHDOG_MEM_GUARD`, `WATCHDOG_MEM_MIN_GB`, `WATCHDOG_SWAP_MAX_PCT`, `WATCHDOG_MEM_STOP_DEV`), a new schedule verdict (`held`), a new state file (`memory`) and two new commands. Nothing a user's own files name is renamed or moved.

### Watchdog

#### New windows wait while memory is low

- While the machine is short of memory, a schedule entry that is due is **held** instead of launched. Short means less than 4 GB available, or more than 80 % of swap used. The schedules tab shows the entry as `held`, in red, with the reading and the setting behind it. The deck panel carries a red `MEMORY LOW · new windows held` badge, and the phone is told once. Held entries launch by themselves once memory recovers, at 0.5 GB above the line and 2 points under it, so a machine on the edge does not let one more window through every pass. `c` on the dashboard is held too.
- New settings: `WATCHDOG_MEM_GUARD` (`on`), `WATCHDOG_MEM_MIN_GB` (`4`), `WATCHDOG_SWAP_MAX_PCT` (`80`; `100` turns the swap half off). `WATCHDOG_MEM_STOP_DEV` (`0`) can also ask the N newest lanes still running a dev server to stop it, once per episode, through the same hook as the wind-down.

### Lanes

#### `lane-dev`, a dev server that stops itself

- `lane-dev start <dir> <port>` starts a folder's dev server in a session of its own and returns once it listens. `lane-dev status` lists the servers with their memory use. `lane-dev stop <port|dir>` takes the whole process group down. A server nothing has used for 15 minutes (`--idle`, `LANE_DEV_IDLE`) is stopped by its watcher.
- `e2e-slot` is now part of muxtopus. Its new `--dev <dir> <port>` starts the server for one e2e run and stops it afterwards. `install.sh` links both into `~/.local/bin`, but never over a file of your own.

## v5.4.1 — 2026-10-01

The release that puts you in a new window when you press `c`, instead of on
the dashboard for several seconds, and makes a lane window say which lane it
is again. On a busy machine `c` used to take 7–13 seconds; it now takes about
half a second, and claude starts in front of you. The `[muxtopus]` identity
lines, invisible since they moved into the system prompt, are now shown under
Claude Code's banner without spending a turn.

A patch: these are fixes. No command, setting, entry header or file a user
names is renamed or moved.

### Windows

#### `c` puts you in the new window at once, and the window says which lane it is

- `c` → Create now moves you into the new window within about half a second, while claude is still starting. It used to keep you on the dashboard for 7–13 seconds on a busy machine: the watchdog finished scanning every open session before it opened the window, and the dashboard only followed once claude was ready and the first prompt pasted. You now watch the trust dialog get answered and the first prompt arrive in the window itself; the paste goes to that window whether or not you are looking at it.
- A scheduled, `c`-made or restored lane window shows its identity again, under Claude Code's banner: `SessionStart:startup says: [muxtopus] This tmux window is …`, with its slug, its handover file, and one line saying what the first prompt is (or that there is none). Since the identity moved into the system prompt nothing on screen said which lane a window was. This costs no turn, and Claude Code's SessionStart also fires after `/clear`, a compaction and a restore, so the message comes back there too. It is passed with `claude --settings` and adds to your own hooks without replacing them. A `claude` without `--settings` shows nothing, and the watchdog log says so once.

## v5.4.0 — 2026-09-24

The release that lets muxtopus run an orchestrator: a window that splits a plan
into lanes, schedules one entry per lane and an integrate entry, and waits. There
are four new templates (`orchestrate`, `lane`, `integrate`, `sweep`), and
`c ▸ orchestrate ▸ wave / sweep` writes the entry. A work entry may now name a
`template:`; `{{HANDOVERS}}` and `{{STATE}}` are resolved; and a window that is
waiting on its own pending entries is no longer reported `stranded`. A lane's
name may now be 32 characters instead of 22, so `<orchestrator>-<lane>` names
fit. The watchdog also records what each session last said, and the uncommitted
panel shows commits that are not pushed yet.

A minor: new entry headers (`template:` on work entries, `kind:`), new
placeholders, a new setting (`DASHBOARD_COLUMNS_SHOWN`), and new columns at the
end of `status.tsv` and `repos.tsv`. Nothing a user's own files name is renamed
or moved.

One thing to check when you upgrade: a lane that is **still running** and was
named from a `title:` or a file name longer than 22 characters, with no
`slug:`, had that name cut to 22. It is now cut at 32. Its window, handover and
tree row keep the short name, so pin `slug:` to those 22 characters in its
entry until it finishes. Lanes that have finished, and any lane with a `slug:`,
are not affected.

### Orchestrators

#### schedules: templates for an orchestrator — a wave and a recurring sweep

- The next `setup-schedules.py` run adds four templates to the account's `schedules/templates/`: `orchestrate.md` (a wave: splits a plan into lanes, writes one entry per lane and one integrate entry, then ends its turn), `lane.md`, `integrate.md`, and `sweep.md` (reads the watchdog's state files, acts on what has finished, reports, and schedules its own next run: at the next reset unless you give it a cadence, never sooner, and not at all once nothing is open). They are `type: work` templates. Templates you already have, edited or not, are left exactly as they are.
- The shipped options table (`seeds/options.md`) has an `orchestrate` group: full automation, a preview gate before anything irreversible, a separate plan window, one shared rules file, a role per lane, a shared external budget, and the sweep's cadence. An existing `~/.config/muxtopus/options.md` is never rewritten; copy the blocks across if you want them.
- A new manual page, [Orchestrators](https://alexz005.github.io/Muxtopus/orchestration.html), explains the two shapes, when a wave is worth it, how a sweep recurs and stops, which windows it closes and why, and what an orchestrator never does: release, tag or touch `VERSION`.

#### schedules: `c ▸ orchestrate ▸ wave / sweep` creates an orchestrator

- `c` in the schedules view offers a third pick, **orchestrate**, and then **wave** or **sweep**. The entry it writes is an ordinary `type: work` entry whose body is `templates/orchestrate.md` or `templates/sweep.md`, copied so what you edit is what gets pasted, with a `kind: wave` or `kind: sweep` line the executor ignores.
- The options table for an orchestrator offers the `orchestrate` group (full automation, the preview gate, a rules file, the sweep's cadence …) on top of the usual work options. A wave starts with *orchestrate, don't babysit* ticked. A sweep starts with *spawn sub-windows*, the preview gate and the rules file off. Neither starts with *no push*, because full automation pushes. A plain `plan` or `work` entry never sees the orchestrate rows, and the plan template picker no longer lists the four orchestrator templates.
- A sweep is named `sweep-<MMDD>` (`-b`, `-c` … for a second one that day) and pins that as its `slug:`.
- `o` on an orchestrator entry reopens it with the orchestrate rows, read from `kind:`.
- If the template is missing, the picker says so on that row and points you at `setup-schedules.py`. An `options.md` from before the orchestrate group existed gets a notice naming `seeds/options.md` to copy it from.
- `claude-watchdog.sh --check` no longer reports a long entry's body as "empty" now and then.

#### schedules: templates on work entries, two folder placeholders, and a waiting orchestrator is not stranded

- A `type: work` entry may now name a `template:`. The template is pasted first, then the body, then the usual handover footer, and it is read when the window opens, so an edit to a template reaches every entry that names it, including ones already scheduled. A work entry whose template carries the whole prompt can leave its body empty. `claude-watchdog.sh --check` says what will be pasted, and still warns when the template has no file. `resume-status` is still a plan template in practice: the dashboard fills in its `{{STATUS_FILE}}`, the executor does not.
- Two new placeholders are resolved when a prompt is pasted: `{{HANDOVERS}}`, the account's handovers folder, and `{{STATE}}`, the watchdog's state folder (`status.tsv`, `repos.tsv`, `tree.tsv`, `sched-why.tsv`). Before, a body using either was pasted as literal text, with a yellow warning.
- A window that has pending schedule entries set to open under it (their `window:` or `parent:` names it) is no longer reported `stranded`, so there is no red row and no phone alert. Before, an orchestrator that ended its turn to wait for its lanes and its integrate entry turned red after two hours idle.
- `claude-watchdog.sh --check <prefix>-` checks a whole wave: a name ending in `-` that is not itself an entry checks every entry whose file name or slug starts with it, and exits with the worst result. Before, `--check orch-impl-` said "no schedule entry matching" even with seven `orch-impl-*` entries in the folder. A name that matched one entry still does.

### Schedules

#### schedules: a lane's name may be 32 characters

- A slug, the name a lane carries as its window, its handover file and its row in the window tree, may now be 32 characters instead of 22. A longer `title:` is no longer cut short. An orchestrator's `<orchestrator>-<lane>` names fit: `orchestrate-plan-` alone was 17 of the old 22.
- A title over 32 characters is still cut, and `--check`, the log and the dashboard still say so and name the slug it became.
- The schedules table's SLUG column grows to fit the longest slug on screen, up to 32 characters, so a long name is drawn whole instead of with an ellipsis. With only short slugs it is the width it always was.
- The name field on the `c` form is padded to the new limit, so that row is ten columns wider.

### Watchdog and dashboard

#### watchdog: the last thing each session said

- `claude-watchdog.sh --status` has a `SAID` column: the first 80 characters of each session's last text, on one line — what it last told you, without switching to its window. A session with nothing to read (a background job, a plain shell) says `-`. `--status` also names its columns now, in a `#` line above the rows.
- The dashboard's claude table has a `SAID` column too, **hidden until you ask for it**: esc ▸ Settings ▸ Columns, `enter` on `claude · SAID`. At 80 columns it is one `shift-→` away and cut with an ellipsis; from about 113 columns it shows all 80 characters.
- It is the session's last *text*: a window that has since run a tool shows what it said before that, and IDLE beside it says how old the turn is. It never leaves the machine — no phone notification carries it.

#### dashboard: unpushed commits show up beside uncommitted files

- The uncommitted panel on the main view now lists a tree that is ahead of its upstream even when nothing in it is modified, with `↑n` beside the file count for n commits not yet pushed (`0 ↑2` is a clean tree two commits ahead), and the panel's title adds how many commits are unpushed in all. An unpushed commit lives only on this disk, which is what the panel is there to warn about.
- The count is against the last `git fetch`: the watchdog never fetches and never touches the network. A branch with no upstream, or a detached HEAD, shows no arrow rather than a `↑0` nobody measured.
- `repos.tsv` in the watchdog's state folder gains three columns after the three it had: branch, ahead and behind (`-` when they cannot be known).

## v5.3.3 — 2026-09-23

The release that prices Opus 5.5. Sessions on `claude-opus-5-5` showed `no price`
in the insights view and `muxtopus stats`; the seed price table now carries Opus
5.5's own list prices.

A patch: a new row in a seed file; nothing a user's own files name is renamed or
moved, and an existing install keeps its own price table.

### Insights

#### insights: Opus 5.5 sessions are priced

- The insights view and `muxtopus stats` price Opus 5.5 sessions (`claude-opus-5-5`) and show their share of the context window, where before they said `no price` and skipped the %. Opus 5.5 has its own list prices, lower than Opus 5's: $4 in, $20 out, and $0.20 for a cache read.
- The installer copies `seeds/prices.md` only onto a machine that has no price table, so an existing install keeps showing `no price` until you copy the `claude-opus-5-5` block from `seeds/prices.md` into `~/.config/muxtopus/prices.md`.

## v5.3.2 — 2026-09-22

The release that stops a new window spending its first turn on its own
name. A window opened from the dashboard with `c` and no first prompt used to
receive the seven `[muxtopus]` identity lines as its first message and answer
them; the form said "opens on a blank claude" and it did not. The identity now
rides in the session's system prompt, where it costs no turn, and an empty
first prompt opens a blank claude. The installer's closing block takes the
shape of Claude Code's own: a tick or a warning, the packages to fix, and the
one line to run.

A patch: nothing a user's own files name is renamed or moved; the command
line, the config keys, the entry headers and the folders are what they were.

### Windows

#### the identity lines move into the system prompt; an empty first prompt opens a blank claude

- A window opened from the dashboard with `c` and no first prompt now opens at a blank prompt. Nothing is pasted and nothing is typed. Before, it received the seven `[muxtopus]` identity lines as its first message and spent its first turn answering them.
- Every scheduled and restored lane window still knows which window it is, its slug and its handover file: those lines now go to `claude --append-system-prompt-file`, where they cost no turn and hold for the whole session. A `work` body is pasted as before, without the header on top.
- A `claude` too old to take that flag gets the identity pasted at the top of the first prompt, as every window did until now, and the watchdog log says so once.
- `claude-watchdog.sh --check --body` prints the identity and the paste as two separate blocks, and says when an entry pastes nothing.

### Install

#### the closing block says whether it worked, and what to run

- The report ends with `✅ Done.` when muxtopus can run, or `⚠  Done, but muxtopus cannot run yet:` over the packages to install or update, then a `⚠  Setup notes:` block with the exact `export PATH` line to execute before `muxtopus` works in this shell.

## v5.3.1 — 2026-09-22

The release that makes the installer's last screenful true. An install on an
Ubuntu 20.04 box ended `Done. Start with: muxtopus` under a tmux too old to
run it and a `claude` the shell could not see, with both facts forty lines up
in step 1 of 7. The report now ends with what actually stops muxtopus from
running, and with the one line to paste into the shell you ran it from.

A patch: nothing a user's own files name is renamed or moved; the command
line, the config keys and the folders are what they were.

### Install

#### the last thing printed is the thing to act on

- The report now ends with what actually stops muxtopus from running, if anything: a `tmux` older than 3.2 or no `claude` is repeated under `Done, but muxtopus cannot run yet`, with what to do and the path of `install.sh` to run again. Before, those warnings sat in step 1 of 7 and the report still ended `Done. Start with: muxtopus`.
- The `export PATH=...` line for the shell you ran the installer from is printed at the end, right above `Start with: muxtopus`, instead of in the middle of step 4.
- A `claude` that is installed but not on your shell's `PATH` (its own installer puts it in `~/.local/bin`) is named as such, not reported missing.
- On a distro whose repository only has an old `tmux`, the advice no longer amounts to "reinstall the version you have"; it says the newer one has to come from elsewhere.
- The data folders are seeded after the Python step, with the Python it settled on, and a failure to seed them is reported. On a machine with only Python 3.8 they were silently not seeded.
- `muxtopus` refuses to open a session when `claude` is not installed, with one line saying so, rather than opening a window that says "command not found".
- "Start with" lists one command; the second account, named sessions and `-l` are under `muxtopus -h`.

## v5.3.0 — 2026-09-22

The release that makes the dashboard fit a narrow terminal and explain itself.
Every table column can now be chosen, pinned or scrolled out of the way instead
of being squeezed to an ellipsis; every menu row says what it does on a line of
its own, and a new `Settings ▸ Hints ▸` turns all of that back off. Lane windows
lose the `➥` markers from their names — an automatic, logged, one-time rename on
first start. And two things that had been failing quietly on a machine without
`jq` — release notes and wind-down directives — work there now.

A minor: new keys (`Shift-←/→`), new menus and new settings, nothing renamed or
moved that a user's own files name.

### The main view fits

#### choose, pin and scroll the main view's columns; hide its panels

- **A narrow terminal no longer squeezes every column to an ellipsis.** A
  column is drawn at its full width or it is not drawn at all. At 80 columns
  the claude table used to cut SPENT, IDLE and DIRTY to `…` and lose MON and
  WINDOW outright; it now draws five whole columns and says on the panel's
  bottom border that six more are to the right.
- **`Shift-←` and `Shift-→` scroll a table sideways**, through the columns
  that are not pinned. They move the table the cursor is in — a lane row
  scrolls the lanes table, a session or the desktop-extras row scrolls the
  claude table. Plain `←` `→` still fold the window tree, and the footer
  names the new pair beside them.
- **Pinned columns never scroll off and are never squeezed.** Until you
  change it that is the column that names each row — LANE and WINDOW —
  because a table scrolled sideways with its name column gone is a grid of
  numbers about nothing.
- **The panel's bottom border counts what is off each side**: `◀ 2 more ·
  3 more ▶ · shift-←→`, the same place and the same voice the tab strip
  already uses for `←→ tab 7/9`. Nothing is written there when every column
  fits. If the columns you pinned do not fit by themselves, it says that in
  words rather than offering a key that cannot move.
- **`esc ▸ Settings ▸ Columns`** lists every column of both tables and
  `enter` cycles it shown → pinned → hidden. Each row says what is true of
  the screen behind the menu, including which side an off-screen column is
  on — which is where "where did RESUMED go" is answered, since a panel
  title cannot hold nine column names. ACCOUNT is always listed, even though
  the lanes table only shows it under `f`.
- **`esc ▸ Settings ▸ Panels`** leaves a whole section out: the deck header,
  the lanes table, the uncommitted trees or the system line. That is your
  choice and not the short-terminal rule, so the `hidden: short terminal`
  note never names a panel you hid. Hiding the system line moves the desktop
  extras action into that menu, so it stays one `enter` away instead of
  disappearing with the line it sat on. The claude table is the screen
  itself and cannot be hidden.
- **Nothing you hide can lose you anything.** A hidden column keeps its data
  — the row, the session menu and `enter` never read one — a hidden lanes
  table leaves `f` and the uncommitted panel, and every hidden column is
  named in the menu that hid it.

#### the engine underneath, and Shift-←/→ as real keys

- **Shift-← and Shift-→ are now keys the dashboard can tell apart** from a
  plain ← and →, which it could not before: both used to arrive as the plain
  arrow, so a key that scrolls a table sideways had nowhere to live. Every
  other modified arrow is unchanged on purpose — ctrl-←, alt-→, ctrl-shift-←
  and Shift-↑/↓ all still just move the cursor.

### The menus explain themselves

#### every row says what it does, on a line of its own

- **Around 120 rows across every menu were split this way.** Where a row read
  `Duplicate as a new pending entry  and open it in the editor`, the row is
  now `Duplicate as a new pending entry` and the rest appears dim at the
  bottom of the panel while the cursor is on it. Rows that never explained
  themselves — and could not, with the explanation glued to a label that had
  to stay short — have an explanation now.
- **A submenu says what it is for once you are in it.** The submenu rows
  (`Settings ▸`, `Tabs ▸`, `Updates ▸`, `Notifications ▸`) are just their
  names, and what each one is for is written under the title of the menu it
  opens, where it is read when it is about to be true rather than every time
  you pass the row.
- The line is there for the whole time the menu is open and blank on a row
  with nothing to say, so nothing moves under your eyes as you arrow down the
  list. A sentence too long for it wraps once and is then cut with `…` rather
  than pushing the menu taller.
- **esc comes back to the row you came from.** `Settings ▸ Tabs ▸`, then esc,
  used to land on the first Settings row; it now lands on `Tabs ▸`, and it
  still finds it on a day when a row has appeared or disappeared above it.
  The `Back` row at the foot of a submenu does the same thing. Opening a menu
  fresh with esc, space or `c` still starts at the top.
- **A centred menu is no wider than 78 columns.** The `modal` layout drew a
  panel as wide as its widest row, which was a band right across a wide
  terminal. It is capped now — and a menu of short rows is narrower still —
  so a menu is a box you read rather than a line you track across the screen.
  The pickers and prompts a menu opens are capped the same way. The `table`
  and `bottom` layouts are unchanged.

#### and a new `Settings ▸ Hints ▸` turns any of it off

- Four switches: **Row descriptions** (the dim line just described, and a
  submenu's own header), **Menu hint line** (`↑↓ pick · enter choose · esc
  close` inside a panel), **Footer key line** (`q quit  r refresh  R reload …`
  under the main view, and the same line under the schedules, handovers and
  insights views), and **Inline table notes** (`(navigate by arrows)`,
  `(enter reclaims)`, `(f: all)`). All four start on, so nothing changes
  until you ask.
- **Expert mode is one row for all four.** With everything on it turns
  everything off; from anywhere else, including half-and-half, it turns
  everything back on. Its label says which state you are in and its
  description says where the next `enter` goes.
- **Turning one off makes the panel smaller**, not blank — the line stops
  being reserved, so a menu with its descriptions and hint line off is two
  lines shorter than the same menu with them on.
- **A message still reaches you whatever is off.** With the menu hint line
  off, that line comes back for the eight seconds a notice lasts and carries
  the notice alone. With the footer key line off, the notice, the counts
  other views add to that line and the limit-reset flourish all still draw.
  Facts stay beside the notes that go: `(f: all)` is guidance and can be
  hidden, the `· 3 hidden` next to it is the table telling you it is not
  showing you everything, and that never can.

### Lanes are named for their slug

#### the ➥ markers are gone

- A lane's tmux window is now called `checkout-refactor`, not
  `➥checkout-refactor`, and a sub-window is `cart-api`, not `➥➥cart-api`. The
  markers said two things, and both already had better homes: *this is a lane*
  is recorded in `tree.tsv` and in the schedules and handovers on disk, and
  the *depth* is `tree.tsv`'s parent column — which is what `t` on the
  dashboard has always drawn its indented tree from. The arrows were a second
  copy, visible in tmux and read by nothing.
- **Windows opened by an older release are renamed once**, on the first start
  after upgrading, and every rename is logged. Only lanes are touched, never
  onto a name another window already has, and `claude-watchdog.sh
  --migrate-names --dry-run` shows what it would do first.
- **A window you open by hand is still not a lane.** It is not listed, not
  watched, and not adopted into the tree until a claude session is running in
  it — and even then only if a schedule entry or a handover names it. That
  behaviour was previously a side effect of the arrow being absent; it is now
  a test of its own (`tests/test_lane_names.sh`), because removing the arrow
  is exactly the change that could have broken it.
- The dashboard, the manual and the screenshot all say the plain name now.

### Without jq, quietly, for months

#### release notes arrive on a machine without jq

- `What is in <new>…` printed *"Release notes for muxtopus X.Y.Z could not be
  fetched"* on every machine that has no `jq` — which is the ordinary fresh
  box — for a release whose notes were sitting in the reply it had just
  downloaded. It called `jq` directly instead of `mux_json`, so the bundled
  JSON reader never got a look in.
- **That message is no longer cached.** It was written into
  `notes-X.Y.Z.md`, the file that exists so the notes are fetched once, so a
  laptop that happened to be offline for the first `What is in…` never saw
  that release's notes again however long it was online afterwards. A failed
  fetch is now the absence of an answer rather than a stored one, and the
  next try is a real one.
- **The `prerelease` channel works there too.** Its check also required `jq`
  and silently found no release at all without it, which reads on the
  dashboard as "checked just now, nothing new".

#### notifications and the wind-down hook no longer need jq without saying so

- The last scripts that called `jq` directly — `claude-notify.sh` and
  `claude-winddown-hook.sh` — go through `mux_json` like everything else.
- **The wind-down hook now works with no jq at all.** It reads a session id
  out of the hook payload and JSON-escapes the directive; without jq it used
  to exit quietly, so wind-down directives were never delivered on a machine
  that had none. Its fast path is unchanged: nothing is sourced and nothing
  is forked until a directive is actually being delivered.
- **Telegram says what it needs, instead of failing silently.** Its API
  replies use filters muxtopus's own JSON reader deliberately does not
  implement, so that backend genuinely needs the real `jq` or the `jq` python
  wheel. It now names that, once, with the two commands that fix it — where
  before it simply did nothing, on a machine where nothing said why.

### Smaller things

#### the header says when you are running a checkout, not a release

- On a machine that develops muxtopus, `~/.local/bin/muxtopus` is a symlink
  into the checkout, so the dashboard runs `main` — and between a merge and a
  tag `VERSION` still names the last release while the code is something
  else. The header now adds `(unreleased · <sha> · N changes)` beside the
  version: the commit it is actually running, and how many `changes/*.md`
  fragments are waiting for a number.
- Dim, not yellow: *a newer release is out* is something to act on, this is
  something to know. Silent whenever the question does not arise — an
  installed release has no `.git`, and on the day of a release HEAD is the
  tag.

#### the repo's design plans leave, and its conventions arrive

- `docs/plan-*.md` are **gone**. They were the notes each feature was designed
  from, kept beside the manual and hidden from the site. They went stale
  faster than the code they described — which is the argument against shipping
  them at all. What was worth keeping is already in the manual and in the long
  *why* comments at the top of every file, both of which stay true because
  they travel with the code. Every reference to a plan now points at the
  manual page that covers the same ground.
- **`CLAUDE.md`** and **`SKILLS.md`** are new, for anyone contributing with an
  agent. `CLAUDE.md` is the short list of things that are easy to get wrong
  here and expensive when you do — the release number lives in one file, the
  tests need the venv's Python, `jq` is never called directly, a bare `tmux`
  command reaches the real server. `.claude/skills/` carries the two
  procedures worth repeating exactly: starting a lane, and cutting a release.

#### and one test that had stopped testing anything

- `tests/test_stats_watchdog.sh` stubs the interpreter the watchdog runs the
  python half on, to prove the five-minute collect cadence and that a
  collector which throws does not fail the pass. It stubbed `python3` on
  `PATH`; the watchdog stopped naming `python3` at the call site when the
  python half moved to `$MUX_PYTHON`, so the stub was never reached and ten of
  its thirty-one checks had been failing ever since. CI runs only the python
  half, so nothing caught it. The guard was working the whole time; nothing
  was proving it.

## v5.2.3 — 2026-09-22

A patch, and an apology for the last one. v5.2.2 taught the dashboard to wake
the watchdog so a new window appears in about a second; it woke it with a
signal that kills a watchdog which does not expect it, which is every watchdog
still running the previous release's script. Upgrade past it.

#### the nudge no longer kills an older watchdog

- The previous release made the dashboard wake the watchdog with SIGUSR1 so
  a new window appears in about a second. **SIGUSR1's default action is to terminate**, so
  the first `c` after upgrading killed any daemon still running the previous
  release's script — which is every daemon that had not been restarted yet.
  Where systemd manages the watchdog it came straight back and the only trace
  was a restart; on a machine without systemd, which is exactly what the
  faster `c` was written for, it stayed down until the next `muxtopus`.
- The nudge is now SIGCONT, whose default action on a running process is to
  do nothing, and which can still be trapped. An older daemon ignores the
  nudge and keeps polling as it always did; a current one wakes.
- The nudge is also only sent to a daemon whose pid file says it installed
  the handler, so it cannot reach a process that is not ours.

## v5.2.2 — 2026-09-22

A patch, and every line of it is a fix for something that did not work on a
fresh machine. Nothing was renamed, no setting changed meaning, and no file
moved, so the number moves in its last place.

Three failures found on one newly installed box, where the usage figures were
blank and `c` produced no window at all. They turned out to be unrelated:
Claude Code's trust dialog, a missing `jq`, and a watchdog that was running
but never armed. The fourth change is the one that made the others tiring to
find — the dashboard said "scheduled" whether or not anything was listening.

Upgrade by running the new release's `get.sh`, with `muxtopus update` from a
release install, or `git pull && ./install.sh` in a checkout.

### Usage and dependencies

#### usage: the numbers are read again, and jq is no longer required

- The usage probe now ANSWERS the trust dialog instead of stopping in front
  of it — the same Down/Enter on "Yes, I trust this folder" that the
  scheduler and the restore have always used for the windows they open. On a
  machine whose folder had never been accepted, every reading failed as
  "<account> has not trusted <folder>" while the launcher was quietly
  accepting the same dialog in the same folder all day.
- The probe also picks a folder it can actually enter. It used to choose any
  folder the account had accepted, which on one box was `/root` — left there
  by a `claude` run under sudo, and unreadable by the user who owns the
  session, so the probe fell back to home and hit the dialog anyway.
- **jq is optional.** It was a silent hard requirement at ~60 call sites and
  only three of them ever checked for it, so a machine without jq could not
  read `sessions/<pid>.json` at all: no sessions, no token counts, no model
  on the dashboard, reported as "0 session(s)". Muxtopus now reads JSON
  through `mux_json`, which uses the real jq when it is installed, libjq via
  the `jq` PyPI wheel when that is importable, and its own small reader
  otherwise. Installing jq is still worth it and the installer still says so
  — it just no longer decides whether the watchdog can see your sessions.

### Schedules

#### c: the window is actually created, and in about a second

- **New windows are opened again on machines without systemd.** `c` writes a
  schedule entry and the watchdog opens the window — but a disarmed watchdog
  drops every entry, and the no-systemd start path (a container, WSL, macOS,
  a bare login) never armed it: arming lived only in the systemd install
  branch. On one box the daemon had been running 39 minutes, an entry had
  been `pending` for 19 of them, and the log read "0 pending schedule(s)".
  The daemon now arms itself the first time it starts, records that the
  decision was made, and says so in its log — so disarming with `w` still
  sticks.
- **A window appears in about a second instead of up to thirty.** The
  dashboard used to write the entry and wait for the next poll, which read
  as the keypress having been ignored. It now nudges the watchdog, which
  takes its next pass immediately.
- **And when the watchdog cannot act, the form says so.** A disarmed
  watchdog used to get "scheduled ➥name" exactly as a working one did. The
  form now carries a warning row, and Create reports that the entry was
  written but nothing will open it until you press `w`.

### The dashboard

#### c: the name is typed in the Create row, and esc is instant again

- **esc opens the menu straight away.** A lone Escape used to take the full
  250ms that a split escape sequence is allowed, because a bare ESC looks
  like the start of one — a quarter second of nothing on the key that leaves
  every view. The two waits are now separate: 100ms to tell Escape from an
  arrow, and the old generous budget once a sequence has actually begun.
  `MUXTOPUS_ESC_TIME` overrides it on a slow link.
- **No name modal.** `c` opens the form directly with the name already in
  the first row — `Create ➥[muxtopus-crane]` — and you type into that row.
  The field is padded, so nothing moves sideways as you type; the first
  character replaces the whole offer; a space becomes the hyphen a slug
  would have had anyway. `c enter` is now the whole gesture, one keystroke
  fewer than before.
- **Press `c` again and it offers a different name.** The suggestion used to
  be seeded from the folder alone, so the second look gave the same word —
  the only thing that moved it on was a name being *taken*, which one you
  just declined is not.
- **Model, Effort and Permission mode say what you will actually get.**
  Those rows read `(account default)`, which names the mechanism — no flag
  is passed — and never the outcome. They now read the value out of the
  settings.json that will apply (the project's `settings.local.json`, its
  `settings.json`, then the account's) and name it and the file. When
  nothing sets it anywhere the row says `unset`, which is a different and
  honest answer: the CLI's own built-in default applies.

## v5.2.1 — 2026-09-21

A patch. The interpreter v5.2.0 fetches when a machine has no `python3` >= 3.10
never got as far as being unpacked — it asked for a checksum file that does not
exist, so every download was refused and the machine quietly fell back to the
bash renderer. Nothing else changed.

Upgrade by running the new release's `get.sh`, with `muxtopus update` from a
release install, or `git pull && ./install.sh` in a checkout.

### Install

#### install: the fetched python actually arrives

Three bugs, all of them found by installing the published release in a clean
container rather than by reading the code:

- **The checksum was looked for in the wrong place.** python-build-standalone
  publishes one `SHA256SUMS` for the whole release, not a `.sha256` beside
  each asset — so every download was refused with `no published sha256` and
  every machine fell back to the bash renderer. The sum is now read from that
  file, by asset name.
- **It chose a release candidate.** The names carry the Python version and
  `3.15.0rc2` sorts above `3.14.7`, so the newest build in the list was a
  pre-release. Only released `3.x.y` builds are considered now, and the
  free-threaded variants — a different runtime offered under a name that
  sorts the same — are skipped.
- **The install hints named packages that do not exist**: `sudo pacman -S
  python3` (Arch calls it `python`) and `sudo pacman -S claude` (not a distro
  package at all — it now points at the Claude Code docs). On Debian and
  Ubuntu the python line asks for `python3-venv` too, which is what the
  dashboard's venv needs.

On a container with no `python3` at all, `./install.sh` now fetches CPython
3.14.7, checks it, builds the venv, and the Rich dashboard and `muxtopus
stats` both run.

## v5.2.0 — 2026-09-21

A minor release. muxtopus can now **keep itself current**, and **install a
Python for itself when the machine has none** — each adds settings and
command-line verbs, and nothing a user touches was renamed or moved. The one
behaviour that changes under your hands is `c`: it asks what to call the
window instead of choosing for you.

Upgrade by running the new release's `get.sh`, with `muxtopus update` from a
release install, or `git pull && ./install.sh` in a checkout.

### Keeping itself current

#### updates: muxtopus keeps itself current

- It checks GitHub for a new release once a day and says so on the dashboard
  — a line in the footer, a row under `esc`, and the full story in
  `esc ▸ Settings ▸ Updates`. One request that follows the
  `releases/latest` redirect: no token, and nothing about your machine in it.
- Taking one swaps the install, keeps the release it replaced, and reloads
  every watchdog and the dashboard onto the new code. **Your claude windows
  keep running** — they are processes in panes and nothing touches them, so
  there is no "restart to apply".
- `muxtopus update --rollback` puts the kept release back, in one move, out
  of `~/.local/lib/muxtopus.prev`. Rolling forward again works too.
- Three settings, shared by every account: `MUXTOPUS_UPDATE_MODE`
  (`notify`, `download` or `off`), `MUXTOPUS_UPDATE_EVERY` and
  `MUXTOPUS_UPDATE_CHANNEL` (`stable` or `prerelease`). `off` means no
  request is made at all.
- A fourteenth notification switch, `MUXTOPUS_NOTIFY_UPDATE`, off by
  default: the phone hears about a release once per version, ever.
- It refuses to touch a git checkout (`git pull` is that one's update), and
  refuses to run an installer whose sha256 is not the one published beside
  it.
- On the command line: `muxtopus update`, `--check`, `--apply`,
  `--rollback`.

### The dashboard

#### dashboard: `c` is one screen, and it asks what to call the window

- `c` opens **one screen** with every parameter on it — folder, model, effort,
  permission mode, where it goes, first prompt — each already filled in from
  the new-window defaults in Settings, and `Create` on the first row. It was
  seven pickers in a fixed order, so changing your mind about the second
  answer meant abandoning the flow and starting again. The form **stays open**
  while you change things: `esc` on a row leaves that row alone, `esc` on the
  form abandons the whole thing.
- **The name is asked first**, with an offer in the brackets:
  `name (the slug…): _ [repo-b-quail]`. The line starts empty, so typing a
  name of your own is typing it rather than backspacing over one, and `enter`
  on an empty line takes what is in the brackets. A window you have no
  particular opinion about is `c` `enter` `enter`.
- **The offer is the folder and one word** — `scripts-otter`, `repo-b-quail`
  — checked against every window and every pending entry before it is
  offered. The second window in a folder used to be `scripts-2` and the third
  `scripts-3`, and a digit tells you nothing about which of the three you are
  looking at, while a word can be said out loud. The same folder always offers
  the same word until that name is taken, and a folder like `~/.code` no
  longer suggests the hidden slug `.code`.
- **Two sub-window rows under `Create`**, whenever the cursor is on a live
  session: `empty, no prompt`, and `continues from its handover`, which pastes
  the brief `Schedule ➥resume` uses — read `STATUS-<parent>.md` and carry on
  from its *How to resume* section. Both make a `➥➥` child of that window, one
  `enter` each; the handover row is greyed with the reason until that lane has
  written one. `Create` still makes a top-level window.
- **It takes you to the window.** There is none to jump to when you press
  Create — the watchdog opens it a pass later — so the form remembers the
  slug, the key line reads `opening ➥name`, and the tmux client moves there
  the moment the window appears. `Ctrl-b 0` comes back to the dashboard.
- **A picker, a prompt or a confirm now goes where `Menu layout` says**, like
  the menu that opened it: centred on `modal` (the new default), under the
  cursor's panel on `table`, in the footer on `bottom`. `modal` used to give a
  centred menu and then a footer panel for the answers that menu was
  collecting.
- A permission mode of `(account default)` now writes **no**
  `permission-mode:` header at all, which is what the launcher already meant
  by an absent one: no `--permission-mode` flag, the account's own
  `defaultMode`.

#### dashboard: Page Up/Down and Home/End move a list instead of leaving it

- **pgup/pgdn** move the cursor one screenful and **home/end** jump to the
  first and last row, in the schedules table, the main dashboard list, the
  handovers tab, the insights breakdown, every menu, the options table and the
  pickers. A page is what that list is actually showing, so it is fewer rows on
  a short terminal, and both keys clamp: pgup at the top is the first row, not
  a wrap to the bottom
- those four keys used to decode to a bare Escape, which is the views' own
  "leave this screen" key — pressing End in the schedule view closed the
  schedule view, and Home on the dashboard opened the muxtopus menu. So did
  **F5, Insert, Delete and shift-Tab**, and an escape sequence the dashboard
  cannot name is now ignored instead. A real Escape is unchanged
- the key line on those screens lists the new keys, and `?` has a section on
  them

### Install

#### install: each tool once, and a python when the machine has none

- The check at the top of the install now reports **one line per tool**, with
  its version on it: `+ tmux 3.5a`, `+ python3 3.13.5`. It used to print the
  tool and then print it again from a second check — `+ tmux`, then
  `+ tmux 3.5` — which buried the line that matters under a copy of the one
  that does not. A missing tool now also carries the command that would
  install it on **this** machine (`sudo apt install jq`, `sudo pacman -S jq`…).
- **A `tmux` older than 3.2 is called out** with what it costs: `new-window
  -e` does not exist below it, so a window cannot be given its own account —
  and with the line that updates it.
- **No `python3` ≥ 3.10? The installer fetches one.** Debian 11, Ubuntu 20.04
  and a bare container ship 3.9 or nothing, and the Rich dashboard, the stats
  ledger, the notifications and the schedules view all need 3.10; that is most
  of the program, withheld for a reason you may not have root to fix. It now
  downloads a standalone CPython (astral-sh/python-build-standalone, the same
  builds `uv` installs) into `<data home>/python`, checks it against the
  `.sha256` published beside it, and builds the venv from it.
- **It is muxtopus's python, not the machine's.** Nothing is linked into
  `~/.local/bin`, nothing goes on `PATH`, no system package is touched — the
  only thing that ever runs it is muxtopus, through the new `MUXTOPUS_PYTHON`
  config key. One directory to delete to undo it, and
  `--no-embedded-python` never downloads anything.
- The watchdog, `muxtopus stats` and the notifications resolve their
  interpreter the same way, so stats and Telegram now work on a machine whose
  own `python3` is too old rather than being quietly skipped.

### Fixes

#### watchdog: a hard wind-down no longer stops a window for good

- a window told to wrap up and stop at the hard band is sent the continue
  message once its budget window comes back, instead of sitting idle until
  somebody notices. It never reached the usage-limit banner — it was told to
  stop before it got there — so nothing used to restart it
- only while its handover is still open: a lane whose handover is in `done/` is
  finished and is left alone, as is one that is working, one that is opted out
  of restarts or monitoring, and one whose budget window has not come back yet
- it is visible before it happens: the state reads **`resume due`** on the
  dashboard and in `--status`, and `--dry-run` says `WOULD-RESUME`.
  `WATCHDOG_WOUND_RESUME=off` turns it off

#### the usage probe recognises today's trust dialog

- `claude-usage.sh` matched only the old wordings, so in an untrusted folder it
  sat in front of the new "Is this a project you created or one you trust?"
  dialog for its full twenty seconds, typed `/usage` into it and pressed Enter
  — which on that screen confirms **No, exit**: the session died and took the
  capture file the error pointed at with it. It now says `<account> has not
  trusted <dir>` in a second or two, which is the dead end it was written to
  report. Found on a machine with 679 consecutive failed readings
- the installer writes the `PATH` line on its own merits instead of skipping it
  whenever this shell's `PATH` already has the directory — which is exactly
  when it was needed and never written: after a hand-typed `export`, or on a
  second install in the same shell as the first

## v5.1.0 — 2026-09-19

A minor release: window restore adds a command-line flag (`--restore`) and two
settings (`WATCHDOG_RESTORE`, `WATCHDOG_RESTORE_MAX_AGE`), and nothing a user
touches was renamed or moved. The rest are fixes found by installing v5.0.0 on
a fresh Ubuntu 25.04 machine.

Upgrade by running the new release's `get.sh`, or `git pull && ./install.sh`
in a checkout.

### Restore

#### muxtopus: the windows survive the tmux server dying

- the watchdog keeps a snapshot of every window in the session (name, folder, Claude session id, parent, model/effort/permission mode) and freezes the last one when the session disappears, saying so once in the log and on the phone
- `muxtopus` with no session and a fresh snapshot asks `restore K windows from <ts>? [Y/n]`; `muxtopus --restore` rebuilds them without asking, each running `claude --resume` on its session, in the saved order, names, folders and tree; `muxtopus -l` shows what is frozen; the dashboard's `esc` menu has the same action
- `WATCHDOG_RESTORE=auto|ask|off` and `WATCHDOG_RESTORE_MAX_AGE` (hours) decide what is offered; `auto` also has the watchdog relaunch `muxtopus -d` the moment the server is gone
- every tmux call names its server (`MUXTOPUS_TMUX_SOCKET`, default `default`), so a command typed inside a pane can no longer follow that pane's `$TMUX` to a server it did not mean; the identity lines every scheduled window is pasted say so too, and a repository test forbids a bare `tmux kill-server`

### Install

#### install: muxtopus is on PATH after install, and works under `su`

- the installer adds `~/.local/bin` to `PATH` in `~/.profile` and `~/.bashrc` (or `~/.zshrc`) when it is missing, so `muxtopus` is found in the next shell; `--no-rc` skips it
- under `su user`, which keeps root's `XDG_RUNTIME_DIR`, running `muxtopus` again no longer fails with "Permission denied" on the watchdog's pid file, and no longer starts a second watchdog each time
- the background watchdog started without systemd no longer inherits the `$TMUX` of the pane it was started from

### Relaunch

#### muxtopus: relaunching from inside tmux works

- after Quit, typing `muxtopus` at the prompt the dashboard window drops to starts the dashboard again, instead of failing with "sessions should be nested with care"
- `muxtopus` run from a window of another tmux session switches that client over rather than refusing to nest

## v5.0.0 — 2026-09-19

The first public release: the first tag, the first tarball, and the first
way to install muxtopus that is not a clone of the author's working tree.

### Install

```bash
curl -fsSL https://github.com/AlexZ005/Muxtopus/releases/download/v5.0.0/get.sh | bash
```

That installs **exactly v5.0.0**: `get.sh` downloads this release's tarball,
refuses it unless its sha256 is the one baked into `get.sh` when the release
was built, unpacks it into `~/.local/lib/muxtopus` and runs its `install.sh`.
Nothing outside your home directory, no sudo. Options pass through
(`| bash -s -- --no-watchdog`), and to read it before running it:
`curl -fsSLO <that url>; less get.sh; bash get.sh`. The tarball and a
`SHA256SUMS` are attached to the release as well, for anyone who would rather
unpack it by hand.

**Needs** `bash`, `tmux` ≥ 3.2, `git`, `jq`, `python3` ≥ 3.10 (with `venv`;
on Debian and Ubuntu that is the `python3-venv` package), `curl` or `wget`,
and the [Claude Code CLI](https://docs.claude.com/en/docs/claude-code). The
installer builds the dashboard's Rich venv itself; `systemd --user` runs the
watchdog where there is one.

**Upgrading from a git checkout** (the only way there was before this):
`git pull && ./install.sh` as always. If you switch to the release install
instead, `install.sh` now warns that your existing `~/.config/muxtopus/config`
still pins `MUXTOPUS_DIR` to the checkout, which would keep running the old
code; change that line to `~/.local/lib/muxtopus`.

### Why 5.0.0, and not 1.0.0

`VERSION` already said 4.9.0: it was bumped by hand on every commit through
4.1.0 … 4.9.0 while this was a private set of scripts (the last bump was
2026-09-05), and the dashboard has been printing it in its header ever since.
Starting over at 1.0.0 would make the first release look older than the
build every existing machine is showing, so the lineage continues.

It is a **major** rather than 4.10.0 because a good deal of what changed since
4.9.0 is incompatible with it: the command is now `muxtopus` (the installer
removes the old `mux`, `cc` and `cw` links), each account's schedules, backups
and handovers moved into folders of their own, handovers are no longer written
into the working tree, and the dashboard became a package. Under semantic
versioning that is a 5.

From here on the version is semver over what a user touches: the `muxtopus`
command line, the schedule-entry headers and placeholders, `handover.sh`'s
commands, and the files and formats under `~/.config/muxtopus` and
`MUXTOPUS_HOME`. `VERSION` is the one place the number is written; the
dashboard, `muxtopus --version`, the tarball's name and `get.sh` all read it,
and a test fails if a copy appears anywhere else.

### Release and install

- **`get.sh`**, a one-line installer attached to every release, pinned to that
  release's tag and checksum (above).
- **`install.sh` builds the dashboard's venv.** Before, a fresh machine got the
  plain bash renderer unless you followed a warning by hand; now it builds
  `.venv` with Rich (`--no-venv` to skip) and checks for Python ≥ 3.10, the
  real floor, measured: the Python half fails to import on 3.9.
- The dashboard also runs on a **system `python3` that has Rich** when there is
  no venv beside it, which is what a distribution package of Rich gives you.
- `install.sh` warns when your config pins `MUXTOPUS_DIR` to a different
  checkout than the one you are installing.
- **`muxtopus --version`** (`-V`).
- A scheduled work window used to be told to finish with
  `~/.code/scripts/handover.sh done <slug>` — a path that exists only on the
  machine this was written on. It now names the `handover.sh` of the install
  that launched it.
- `release.sh` builds a release from its tag: a reproducible tarball, `get.sh`
  and `SHA256SUMS`. `docs/releasing.md` is the whole procedure.

### Since 4.9.0, before there were fragments

The `changes/` convention arrived with the dashboard split on 2026-09-17.
What landed between 4.9.0 and then, from the commit log:

- **`muxtopus`, one command per account.** It opens the account's tmux session
  (window 0 the dashboard, 1 Claude) and brings up its watchdog.
  `--profile=NAME` or `-w` picks the account, a link named `muxtopus-NAME` is
  that account, `-l` lists accounts, sessions and watchdogs, `-c` prints an
  account's effective configuration, and naming an account that does not
  exist asks before creating it (`--create` for scripts).
- **One account, one of everything.** The account picks its Claude config dir,
  and every path follows it: session name, schedules, backups, handovers,
  watchdog state and usage cache. The account is exported into the tmux
  session, so every window opened later — by hand, by the dashboard or by the
  watchdog — inherits it instead of falling back to the default account.
- `Ctrl-b w` lists this account's windows only; `Ctrl-b W` lists every session.
- **Scheduled windows grew up.** `after: a, b` holds an entry until every named
  lane has finished; `parent:` draws a window under another, kept contiguous
  as a tree that `←` `→` folds; every pending entry says why it has not fired;
  `claude-watchdog.sh --check` resolves an entry without launching it.
  New headers `model:`, `effort:`, `permission-mode:`, `watchdog: off` and
  `monitor: off`, and placeholders such as `{{SLUG}}` and `{{HANDOVER}}`,
  resolved when the window opens.
- **The options table** (`~/.config/muxtopus/options.md`): a checkbox step
  between the template and the editor, reopened on a pending entry with `o`.
- A window nothing will ever resume is drawn **`stranded`**, and the watchdog
  writes a heartbeat so "is it alive" has an answer.
- **The esc menu and the settings store** (`dashboard.conf`); menus drawn as a
  table, a modal or a bottom sheet to fit the terminal; `space` opens a
  schedule entry's own menu; `c` starts a new Claude session as a due
  schedule entry.
- **Telegram that answers.** `claude-notify.sh --setup` walks you through it;
  a window waiting at a permission prompt can be answered from the phone, and
  the bot answers `/status` and `/pending`.
- **The usage ledger** and `muxtopus stats`, the report on the command line
  (the dashboard half is under Insights below).
- Fixes: the account's config dir reaches the tmux session, so each account's
  budget probe reads its own budget; a closed window leaves the table on the
  next redraw; handover paths are built from the slug, never from the
  window's display name.

### Dashboard

#### dashboard: a package, and a new view is one new file

No user-visible change: every screen, key, menu and help section draws
exactly as it did, proven against 148 golden screens taken from the untouched
code before the split and reproduced byte for byte by every commit in it.

- `deck_status.py` is now the shell -- argv, the terminal, the main loop --
  at 298 lines instead of 3768, and the dashboard proper lives in a
  `dashboard/` package.
- Views and menus are DISCOVERED, not listed: a file dropped into
  `dashboard/views/` appears as a view or a tab, and can add an esc-menu row,
  a badge on a session, a note in the footer, a help section, a setting and a
  state style, with no other file edited. Proven by dropping one in
  (`tests/sandbox/onefile.sh`, 21 checks).
- A module that fails to import is skipped with a red notice naming it, and
  the rest of the dashboard runs.
- `?` is assembled from what the loaded modules say about themselves, so it
  describes the dashboard you are actually looking at.
- `docs/dashboard-views.md` documents the protocol, the registries, the key
  routing rule and what may cross a view boundary.

#### dashboard: handovers and questions, where the schedules are

The `s` screen has a second tab. `←` `→` moves between them; the strip names
both and carries their counts, so from the schedules you can still see how
many handovers are open and how many question files are waiting on you.

- Every lane's STATUS and QUESTIONS file in one list, from BOTH folders,
  ordered by what is OWED: unanswered questions first, then open handovers,
  then everything finished. Each row says how old it is, which window the
  lane ran in and whether that window is still open, and how many pending
  schedule entries are waiting on it.
- **A fork can be answered without leaving the dashboard.** `enter` on a
  question file walks its forks one at a time, offers the lettered options as
  rows with the recommended one already picked, and writes your answer into
  the file the moment you give it — with the editor one key away on every
  screen, because no parser will understand every lane's prose.
- `space` acts on a row: view, edit anyway, open its window, mark done, mark
  answered, or tell that lane's window its answers are in. Marking a handover
  done launches everything held `after:` it, so the confirm names them.
- Two filters, `f` for finished rows and `a` for question rows, and both are
  remembered between runs — `R` no longer resets them. What a filter hides is
  always counted on the panel border.
- On the main view, a session whose lane has an unanswered question file
  carries a yellow `?`, and the key line says how many are waiting.
- `handover.sh` gains `answered` and `unanswer`; `done` now carries an
  answered question file into `done/` with its handover and leaves an
  unanswered one where it is, because a finished lane's open forks are still
  owed a look.
- Question files are read from both folders. The old panel looked only in the
  legacy one and therefore usually showed nothing at all.
- A lane that ran, was marked done and then ran again has two handover files,
  and `after:` has always treated it as finished. The row now says so, in
  yellow, instead of quietly disagreeing with the executor.

#### dashboard: insights on `i` — what was used, and what it would have cost

A new screen on `i` (also `ESC ▸ Insights`), drawn from muxtopus' own ledger,
which outlives the transcripts it was read from — Claude Code deletes those
after 30 days, so anything older than that only exists because muxtopus kept
its own record.

- Eight rows of figures — tokens, cache, API-equivalent cost, context,
  sessions, budget, lanes, rhythm — and one breakdown table under them.
- `←→` the period (today · this week · last 7 d · this month · last 30 d ·
  all), `g` the grouping, `enter` drills in (a project into its sessions, a
  session into its days) and backspace climbs back out, `f` filters by
  project, model, lane or main/subagent and `F` clears it, `a` merges every
  account's ledger, `e` exports the screen as `.md`, `.csv` and `.json`, `r`
  collects now.
- **Counts only.** The ledger holds numbers, model ids, tool names, session
  ids and working directories. No prompt, no reply and no tool input is ever
  read into it, and nothing is uploaded. `muxtopus stats --forget
  [--before DATE]` deletes what is there and stops it being counted again.
- The `$` figures are API-equivalent — what the same tokens would cost on the
  API at the list prices in `~/.config/muxtopus/prices.md`, a file the
  installer seeds once and never rewrites. A subscription paid none of it, and
  a model the file does not name shows `no price` rather than a guess.
- A figure that needs a distribution (a median, "vs previous", the month
  projection) says `— needs 7 days` until the ledger has them, so day one is a
  correct sparse screen rather than zeros dressed as findings.
- The watchdog now collects into the ledger every five minutes, so it accrues
  whether or not the dashboard is open. A collector that fails or hangs is
  logged and the pass carries on — restarting a limited window is the daemon's
  job, and counting tokens may never get in its way.

#### dashboard: fits a small terminal

- **The tab strip shrinks instead of spilling off the edge.** When the tabs
  do not fit, their labels get shorter first (full, then short, then an
  initial — the tab you are on keeps its name longest); only then do tabs
  past the first six scroll, with a `«N` / `N»` count of what is off each
  side and `←→ tab 7/9` saying where you are. `←` `→` still visit every tab,
  drawn or not.
- **The footer no longer falls off a short terminal.** On a 24-row client
  (or any small one) the lanes and claude tables give up rows and scroll,
  with `▲ N more` / `▼ N more` like a long menu, and the schedules table
  does the same. If there still is not room, the uncommitted panel and then
  the deck header step aside, and the claude title says so.
- On a narrow terminal the tables drop their least important columns
  instead of squeezing the window names out, and no row wraps onto two lines.
- **Choose which tabs exist:** esc ▸ Settings ▸ Tabs shows or hides each
  tab (saved as `DASHBOARD_TABS_HIDDEN` in `dashboard.conf`). A hidden tab
  leaves the strip and the `←` `→` cycle but nothing is lost: its marks on
  the session rows stay, `s` still gets you in, and the menu has an "Open
  … once" row for each hidden tab. When you hide one of the first six, the
  next shown tab takes its place among the six that never scroll away.
- Down to a 40-column terminal (a phone held upright): the tables keep the
  window names and states, and the handovers tab no longer pushes its
  footer off the screen.

### Notifications and schedules

#### notifications: the dashboard half

- **esc ▸ Settings ▸ Notifications ▸** is where the four things the watchdog
  can tell your phone are switched on and off, one by one: a window waiting
  at a permission prompt, a lane with questions, trouble, a lane finished.
  Two more switches: whether the phone may answer at all, and whether a
  waiting message is allowed to quote the prompt box (that text leaves the
  machine for Telegram's servers). `Set up…` opens the guide in a tmux window
  of its own, `Send a test` proves the phone hears this account, and the top
  row says which backend is configured and when it last sent.
- A window stuck on a permission prompt is drawn **`needs you`, in yellow**,
  instead of sitting in the list as `idle`.

#### notifications: the phone answers a fork

- **An unanswered question can be answered from Telegram.** Each fork arrives
  as its own message with a button per option (★ on the recommended one) and
  **✎ type**; a plain reply to the message works too. The answer is written
  into the QUESTIONS file as `**Answer (user via telegram, <date>):**`, into
  the right fork even if the lane rewrote the file meanwhile, and never over
  an answer given at the machine. The last answer marks the file ANSWERED and
  tells the lane, if its window is open and idle.
- `/questions` lists the unanswered files as buttons; `/pending` now sends
  the forks themselves; the watchdog's questions push carries the buttons too.

#### notifications: alerts when lanes silently stop

- **The phone now hears about the ways every lane can stop without a word**:
  a window whose claude session ended while the window stayed open, the
  account being logged out (the `/usage` probe, an auth error on screen, or
  the credentials file gone), a budget at its limit — which one, and when it
  resets — a schedule entry that cannot be judged (stalled), and a lane
  nothing will ever resume (stranded).
- Each is told **once**, and once more as **`cleared: …`** when it ends. Each
  is its own switch in `esc ▸ Settings ▸ Notifications`. All are on except
  **"A budget crossed a band"** (soft/hard %), which is off: it is a forecast
  the watchdog already acts on, not trouble. Under `/mute` they are recorded
  as sent, so `/unmute` does not replay them.
- Stalled and stranded moved from the "Trouble" switch to switches of their
  own; "Trouble" now means an entry marked error, a failed launch, or an
  entry blocked too long.

#### schedules: `rc: on|off`, and "Send /rc to a new window"

- A schedule entry may say `rc: on`: the launcher sends `/rc` (remote control)
  to the new window once it is ready, before pasting the body.
- `esc ▸ Settings ▸ Send /rc to a new window` (off) makes that the default for
  **every** new scheduled window, hand-written or made with `c`, unless the
  entry says `rc: off`. `claude-watchdog.sh --check` shows the resolved value
  and where it came from.

### Documentation

#### docs: a manual on GitHub Pages, and a README that is a README

- The manual lives at https://alexz005.github.io/Muxtopus/ — the `docs/`
  folder of the repository, so it is as current as the commit you are
  reading: install, the accounts model, every key on the dashboard,
  scheduled windows with the full header field reference, handovers and the
  questions contract, the watchdog's bands and gates, notifications,
  `muxtopus stats`, configuration, and how to contribute.
- The README is what a README is for: what this is, the screenshot, install,
  a five-line quick start, the manual, the licence. Nothing was deleted; every
  section moved into the manual, and a test says so.
- The screenshot is of a mocked machine, not the author's: a tree of lanes
  three levels deep in every state the dashboard can show, with the schedules
  and the handovers tab beside it. `make-screenshot.py` regenerates it from
  `tests/fixtures/screenshot/`, so it can be refreshed after any UI change.
- `?` in the dashboard names the manual.
