---
title: Configuration
nav_order: 12
---
{% raw %}
# Configuration

Four layers of plain shell, all optional — two you write, two the dashboard writes. `profile.sh` sources them and `muxconfig.py` parses them against the same key list, so the shell half and the Python dashboard cannot disagree about where anything lives or what a knob is set to.

```
~/.config/muxtopus/config                           every account: paths and defaults
~/.config/muxtopus/dashboard.conf                   every account, written by the dashboard's Settings menu
~/.config/muxtopus/profiles/<name>.conf             one named account's overrides
~/.config/muxtopus/profiles/<name>.dashboard.conf   one account, written by that account's dashboard
```

The same keys mean the same thing in all of them; the per-account files only narrow the scope. Precedence, lowest first: built-in default, environment, `config`, `dashboard.conf`, `profiles/<name>.conf`, `profiles/<name>.dashboard.conf`. The dashboard-written file sits **above** the hand-written one at the same scope — the menu is where a value was set most recently and most explicitly, and what it writes must be what is read next — and **below** the account's own hand-written file, the existing rule. It is a separate file because `config` is yours and full of your comments, and a program that rewrote it would eventually eat them; the dashboard rewrites its own file whole, atomically, and only reports a setting as saved once it has read it back from disk. **There is no registry of profiles** — an account exists because `~/.claude-<name>` does, and its `.conf` describes it rather than creating it; a second list would only ever drift from the first. The default account has no name and no `.conf`: the shared file *is* its configuration, and named accounts layer on top.

## Every key

| key | default | |
|---|---|---|
| `MUXTOPUS_HOME` | `${XDG_DATA_HOME:-~/.local/share}/muxtopus` | where schedules/, backups/ and handovers/ live. In a profile file: that account's **own** home, with the three folders unsuffixed inside it |
| `MUXTOPUS_DIR` | the checkout `muxtopus` resolves to | only needed when `muxtopus` was copied rather than symlinked |
| `MUXTOPUS_PYTHON` | the venv beside the checkout, else `python3` | the interpreter the Python half runs on. Written by `install.sh` when it had to [fetch one](install.md#no-python3--310-it-fetches-one); unset means: the embedded one under `MUXTOPUS_HOME`, the `.venv` beside the checkout, or `python3` from `PATH`, whichever answers `>= 3.10` first |
| `MUXTOPUS_SESSION_PREFIX` | `claude` | tmux session name, suffixed per account |
| `MUXTOPUS_QUESTIONS_DIR` | | a legacy folder where plan sessions parked their questions; still read by the handovers tab beside the account's own folder |
| `WATCHDOG_INTERVAL` | `30` | seconds between watchdog passes |
| `WATCHDOG_SOFT_PCT` / `WATCHDOG_HARD_PCT` | `65` / `85` | wind-down bands, as % of the session budget |
| `WATCHDOG_FRESH_CTX` | `150000` | context above which restarting from a handoff beats carrying on |
| `WATCHDOG_LOWPRI_WEEK` | `40` | weekly % below which `/low-priority` is offered |
| `WATCHDOG_USAGE_EVERY` | `60` | minutes between the watchdog's `/usage` probes |
| `WATCHDOG_USAGE_STALE` | `180` | minutes after which a budget *reading* is blind: too old to fire `at: reset`'s first gate, and its week figure never holds a launch |
| `WATCHDOG_HEARTBEAT_LOG` | `60` | minutes between the daemon's "still here" log lines |
| `WATCHDOG_STRANDED` | `120` | minutes a lane may sit idle with an open handover and nothing pending naming it before its state reads `stranded`; `0` turns it off |
| `WATCHDOG_STALL_MIN` | `15` | minutes a lane may sit idle **at its prompt**, with an open handover, nothing running (no tool shell, no `N shells` in its footer) and nothing pending naming it, before its state reads [`stalled`](watchdog.md#stalled); `0` turns it off |
| `WATCHDOG_REPORT` | `on` | [reports to the parent](watchdog.md#reports-to-the-parent): one line typed into the window that spawned a lane when the lane is stalled, stranded, finished, asking, stuck at a limit, holding an e2e slot or held by memory — the phone when no parent can hear it. `notify-only`: the phone only; `off`: nobody |
| `WATCHDOG_REPORT_REPEAT_MIN` | `60` | minutes before a problem that still holds is reported again; a new one is reported at once |
| `WATCHDOG_REPORT_E2E_MIN` | `300` | minutes an e2e slot may be held before the holding lane's parent is told; `0` never |
| `WATCHDOG_REPORT_BG_MIN` | `60` | minutes a lane may sit idle at its prompt behind a still-running background shell before its parent is told; `0` never |
| `WATCHDOG_REPORT_E2EWAIT_MIN` | `60` | minutes a lane may wait for an e2e slot before its parent is told; `0` never |
| `WATCHDOG_REPORT_MEM_MIN` | `30` | minutes the memory guard may hold entries before the windows they would open under are told; `0` never |
| `WATCHDOG_REPORT_UNIT_FAILS` | `4` | failed runs in a row of a systemd unit named in `hosts.conf` [`watch_units`](watchdog.md#failing-units) before it is reported; `0` never |
| `WATCHDOG_REPORT_UNIT_PARENT` | *(empty)* | the window (its tree slug) a [failing unit](watchdog.md#failing-units) is reported to; empty: the phone |
| `WATCHDOG_NUDGE_STALLED` | `off` | `on`: a stalled lane is typed one line, once per stall — its background job has ended, read its log and continue. Never a lane whose QUESTIONS file is unanswered; held by the budget cap like a launch |
| `WATCHDOG_DONE_NUDGE` | `5` | `off`, or minutes: a run wrapped in `mux-done run` that ended this long ago, in a window that has been idle at its prompt since before it ended (so its task notification never arrived), is typed the run's summary line, once. Same gates as the stall nudge |
| `WATCHDOG_LOST_RUN_NUDGE` | `on` | `on`: a run wrapped in `mux-done run` whose process is gone with no result (Claude Code's low-memory reaper stops idle sessions' background shells) is typed into its lane as one line asking it to requeue the same command, again after `WATCHDOG_LOST_RUN_COOLDOWN` minutes, `WATCHDOG_LOST_RUN_RETRIES` times in all; a label lost twice is reported to the parent. `off` types nothing; `--health` still lists it |
| `WATCHDOG_LOST_RUN_RETRIES` | `2` | how many times a lane is asked to requeue one lost run. `0`: never — the parent hears at once, with `mux-done retry <label>` as what to run by hand. Not a number: the default, said in the log. Every ask is logged and listed by `mux-done list` |
| `WATCHDOG_LOST_RUN_COOLDOWN` | `30` | minutes between two requeue asks for the same lost run, and how long the last ask waits before the parent is told it went unanswered |
| `WATCHDOG_CLOSE_FINISHED` | `off` | `off`, or minutes: a `done` window idle this long is closed, unless a pending entry names it or opens under it, or a child window of it is still open. The log names the `claude --resume` that brings it back |
| `WATCHDOG_ASK_MIN` | `15` | minutes a [question menu](watchdog.md#asking) may sit unanswered before the window reads `asking` and the orchestrator (or the parent window) is told, once per question; `0` never |
| `WATCHDOG_ASK_PHONE_MIN` | `60` | minutes before the phone is told about the same question, once; `0` never |
| `WATCHDOG_RELAUNCH` | `5` | `off`, or minutes: a lane idle at its [context cap](watchdog.md#relaunch) whose handover asks for the next run gets a `-rN` entry and its old window is closed; 8 times at most |
| `WATCHDOG_WIP_COMMIT` | `on` | before a lane is told to checkpoint (the hard budget band), and once when it stops at its context cap, the watchdog commits what is in its worktree as `wip: <slug> checkpoint` on the branch checked out there. Never pushed; never on a default branch (`main`, `master`, origin's HEAD, `init.defaultBranch`), a detached HEAD, in the middle of a merge, rebase, cherry-pick, revert or bisect, with a locked index, on a `release/*` branch, for a window that has no open handover, or when an untracked, not-ignored file looks secret (`.env*`, `certs/`, `*.key`, `*.pem`, `*token*`, `*npmrc*`, `id_*`: nothing is staged, the log names the pattern); nothing changed, nothing committed. The log says what it did or why not. `off`: only the request |
| `WATCHDOG_WOUND_RESUME` | `on` | send the continue message to a window that a **hard** wind-down told to stop, once its budget window has come back and while its handover is still open; `off` leaves it stopped |
| `WATCHDOG_MEM_GUARD` | `on` | the [memory guard](watchdog.md#the-memory-guard): while memory is low, a schedule entry that is due is **held** (`held` in the schedules tab, a red `MEMORY` badge on the deck panel) and launches by itself once memory recovers; `off` never holds |
| `WATCHDOG_MEM_MIN_GB` | `4` | whole GB; memory is low while `MemAvailable` is under this, and recovers 0.5 GB above it. `0` turns this half off |
| `WATCHDOG_SWAP_MAX_PCT` | `80` | memory is also low while more than this % of swap is used, and recovers 2 points under it. `100` (or `0`) turns this half off |
| `WATCHDOG_MEM_STOP_DEV` | `0` | when the guard trips, tell this many of the **newest** lanes still running a dev server to stop it, once per episode (a directive, like the wind-down). `0` tells nobody |
| `WATCHDOG_BUDGET` | `on` | the [budget guard](budget.md): hold a due entry that would overspend the account (the cap, the session line by priority class, the checkpoint, the week's pace), resume stopped windows in waves, restart big ones fresh. `off` holds nothing |
| `WATCHDOG_BUDGET_PLAN` | `auto` | `auto` reads the account's `rateLimitTier`; `pro`, `max5x`, `max20x`, `team` or `custom` pins a [preset](budget.md#the-presets). Every `WATCHDOG_BUDGET_*` knob below left empty takes the preset's number |
| `WATCHDOG_BUDGET_LANES` | preset (Max 5x: `4`) | most windows working at once; a due entry past it waits |
| `WATCHDOG_BUDGET_HOLD_PCT` | preset (`70`) | hold new launches at this session %; release +10, ops −5, p2 −10 |
| `WATCHDOG_BUDGET_LANE_PCT` | preset (`8`) | session % one working lane burns an hour, for the estimate between readings |
| `WATCHDOG_BUDGET_START_PCT` | preset (`4`) | session % a start costs |
| `WATCHDOG_BUDGET_CHECKPOINT_MIN` | `30` | never start a window that would run out sooner than this, before the reset |
| `WATCHDOG_BUDGET_DAY_PCT` | preset (`14`) | the week's pace; a manual weekly reset counts as a week already spent |
| `WATCHDOG_BUDGET_WAVE` / `_WAVE_MIN` | preset (`2`) / `10` | resumes (and `at: reset` starts) per wave, and minutes between waves |
| `WATCHDOG_BUDGET_FRESH_CTX` | `250000` | a stopped window with more context than this and an open handover restarts fresh from it |
| `WATCHDOG_BUDGET_PROBE_MIN` | `15` | minutes between `/usage` readings while anything works |
| `MUXTOPUS_E2E_SLOTS` | `2` | how many `e2e-slot` runs the machine takes at once (`E2E_SLOTS` in the environment beats it for one run). Shared by every account |
| `MUXTOPUS_E2E_REMOTE` | unset | [remote e2e slots](remote-e2e.md): `host:port,...`, one slot per entry, whose browser runs on that host; skipped while the host does not answer (`E2E_REMOTE` beats it for one run). Shared by every account |
| `MUXTOPUS_E2E_REMOTE_GPU` | unset (`keep`) | what a remote slot does with a test's Linux GPU flags: `keep` sends them as they are; `d3d11` turns `--use-angle=vulkan` into `--use-angle=d3d11` and drops the `Vulkan` feature, for a [Windows browser host](remote-e2e.md#the-gpu-on-a-windows-host) (WebGPU needs it there). A launch without `--use-angle=vulkan` is never changed. `E2E_REMOTE_GPU` beats it for one run. Shared by every account |
| `MUXTOPUS_E2E_GPU_ALL` | unset (`off`) | `on` hands a launch that names no GPU path the host's GPU on a remote or pc slot, instead of SwiftShader, which makes a whole battery run about three times faster on a host with a GPU. A launch that names `--use-angle=`, `--use-gl=` or `--disable-gpu` keeps what it named, which is how a suite that needs software GL stays on it. Local slots are not affected. `E2E_GPU_ALL` beats it for one run. Shared by every account |
| `MUXTOPUS_E2E_PREFER` | `remote` | which kind of free slot a run takes first: `remote` (saves this machine's memory) or `local`. `--local` and `--exclusive` never take a remote one |
| `MUXTOPUS_E2E_REMOTE_ONLY` | unset (`off`) | `on` makes every `e2e-slot` run on this machine `--remote-only`: for a machine whose own browser has no GPU. `--local` and `--exclusive` are refused; `E2E_REMOTE_ONLY=0` lifts it for one run |
| `MUXTOPUS_E2E_PC` | unset | [pc slots](pc-host.md): `name` or `name:n`, comma-separated, hosts named in `hosts.conf`. The whole run (tree, `node_modules`, dev server, test, browser) happens on that host; tried first when `MUXTOPUS_E2E_PREFER` is `remote`. `E2E_PC` beats it for one run. Shared by every account |
| `MUXTOPUS_ORCHESTRATOR` | unset | the window `mux-send orchestrator <text>` types into **from this machine**: a tmux target here (`claude:2`, a window name), or `<host>/<target>` for a window on a [`hosts.conf`](pc-host.md) host, reached over ssh with that host's own `mux-send`. Each machine sets its own, so a lane handed to another machine reaches the orchestrator that launched it rather than whatever window has that number there. Unset: `orchestrator` is an ordinary window name, and `mux-send` says so when there is none |
| `MUXTOPUS_LANE_HOST` | unset | where an entry with no `host:` runs: unset is here; a host name from `hosts.conf` is [there](pc-host.md#lanes-on-the-pc-host); `name:held` is there while this machine's memory guard holds launches and here otherwise |
| `WATCHDOG_RESTORE` | `ask` | what `muxtopus` does with a [frozen window snapshot](restore.md) when there is no session: `ask` offers it at a terminal; `auto` restores without asking, and the watchdog relaunches `muxtopus -d` the moment the server disappears; `off` never offers (`muxtopus --restore` still works) |
| `WATCHDOG_RESTORE_MAX_AGE` | `24` | hours; a frozen snapshot older than this is not offered at start (`--restore` takes it regardless) |
| `MUXTOPUS_TMUX_SOCKET` | `default` | the tmux server every muxtopus command talks to: a name (`tmux -L`) or an absolute path (`tmux -S`), passed explicitly on every call so a command run inside a pane never follows that pane's `$TMUX` elsewhere. `default` is the socket a bare `tmux` uses outside tmux |
| `MUXTOPUS_UPDATE_MODE` | `notify` | what to do about a new [release](updates.md): `notify` checks and says so, `download` also fetches it, `off` never asks. Shared by every account |
| `MUXTOPUS_UPDATE_EVERY` | `24` | hours between release checks; whichever account's watchdog gets there first does it |
| `MUXTOPUS_UPDATE_CHANNEL` | `stable` | `prerelease` also picks up release candidates |
| `MUXTOPUS_NOTIFY_UPDATE` | `off` | tell the phone when a release is out — once per version, ever |
| `CLAUDE_USAGE_MAX_AGE` | `20` | minutes; the dashboard's `u` and `R` refresh only past this age |
| `CLAUDE_USAGE_MODEL` | from `settings.json` | which model's limit line the probe reads |
| `CLAUDE_CONTEXT_WINDOW` | `1000000` | what the dashboard draws the context bar against |
| `MUXTOPUS_NOTIFY_WAITING` | `on` | tell the phone when a window sits at a permission or trust prompt |
| `MUXTOPUS_NOTIFY_QUESTIONS` | `on` | tell it when a QUESTIONS file is new or has a new unanswered fork |
| `MUXTOPUS_NOTIFY_TROUBLE` | `on` | tell it about errored entries, failed launches and long-blocked entries (stalled and stranded have their own switches) |
| `MUXTOPUS_NOTIFY_BLOCKED_AFTER` | `120` | minutes an entry may be blocked before that counts as trouble; `0` never says it |
| `MUXTOPUS_NOTIFY_DONE` | `on` | tell it when a handover reaches `done/` |
| `MUXTOPUS_NOTIFY_INBOUND` | `on` | attach buttons and obey what comes back, and answer the bot's commands |
| `MUXTOPUS_NOTIFY_PANE_TEXT` | `on` | a waiting message may quote the prompt box — that text leaves the machine |
| `MUXTOPUS_NOTIFY_SESSION` | `on` | alert when a window's claude session ends while the window stays open |
| `MUXTOPUS_NOTIFY_AUTH` | `on` | alert when the account is no longer logged in |
| `MUXTOPUS_NOTIFY_LIMIT` | `on` | alert when a budget is at its limit, with which one and when it resets |
| `MUXTOPUS_NOTIFY_LIMIT_BANDS` | `off` | also alert when a budget crosses the soft or hard band |
| `MUXTOPUS_NOTIFY_STALLED` | `on` | alert when an entry cannot be judged at all |
| `MUXTOPUS_NOTIFY_STRANDED` | `on` | alert when a lane is stranded |
| `MUXTOPUS_NOTIFY_TAGS` | `off` | alert when a lane has waited over 30 minutes for an e2e slot, or a finished lane still has a dev server running |
| `MUXTOPUS_SCHED_MIN_BRIEF` | `0` | a work entry whose body has fewer non-blank characters than this is not started (an empty or lost brief waits, the reason shows in `--check`); `0` = off |
| `MUXTOPUS_NOTIFY_DISK` | `off` | alert when the free space on this host's disk (`WATCHDOG_DISK_PATH`, default `/`) is under `WATCHDOG_DISK_MIN_GB` (default `150`); told once, cleared once |
| `WATCHDOG_DISK_MIN_GB` | `150` | GB of free space under which `MUXTOPUS_NOTIFY_DISK` alerts |
| `WATCHDOG_DISK_PATH` | `/` | the path whose disk that alert measures |
| `DASHBOARD_MENU_LAYOUT` | `modal` | how a context menu is drawn: `table` (under the panel the cursor is in), `modal` (centred), `bottom` (the footer, scrolling) |
| `DASHBOARD_NEW_PERMISSION_MODE` | `ask` | the mode preselected when `c` creates a window; `ask` preselects nothing |
| `DASHBOARD_PERMANENT_MODE_SCOPE` | `project` | which `settings.json` *make it the default* writes: `project` (`<cwd>/.claude/`) or `account` (`~/.claude/`) |
| `DASHBOARD_NEW_WATCHDOG` | `on` | `off`: a window `c` creates carries `watchdog: off` and is never restarted after a limit |
| `DASHBOARD_NEW_MONITOR` | `on` | `off`: it carries `monitor: off` and is never wound down |
| `DASHBOARD_NEW_MODEL` | | model alias preselected for a new window; empty is the account default |
| `DASHBOARD_NEW_EFFORT` | | effort preselected for a new window; empty is the account default |
| `DASHBOARD_NEW_CWD` | | working folder offered first by `c` and used by the schedule create flow when the cursor's session has none |
| `DASHBOARD_NEW_RC` | `off` | `on`: the launcher sends `/rc` to every new scheduled window unless its entry says `rc: off` |
| `DASHBOARD_HANDOVERS_DONE` | `off` | the handovers tab's `f`: show finished rows |
| `DASHBOARD_HANDOVERS_QUESTIONS` | `on` | the handovers tab's `a`: show the question rows |
| `DASHBOARD_TABS_HIDDEN` | | tabs hidden from the strip and from `←` `→`, by view name, comma-separated (`handovers`); written by Settings ▸ Tabs |
| `DASHBOARD_COLUMNS_HIDDEN` | | columns left out of the main view's tables, as `<table>:<COLUMN>`, comma-separated (`claude:RESUMED,lanes:RAM`); tables are `lanes` and `claude`; written by Settings ▸ Columns |
| `DASHBOARD_COLUMNS_PINNED` | `lanes:LANE,claude:WINDOW` | columns that never scroll off and are never squeezed, same shape. Unset is the default shown here — the column that names each row; `none` (or an empty value) pins nothing |
| `DASHBOARD_COLUMNS_SHOWN` | | of the columns hidden until asked for (`claude:SAID`), the ones you asked for, same shape; written by Settings ▸ Columns. A key of its own so that a config which already hides a column still starts with SAID hidden |
| `DASHBOARD_PANELS_HIDDEN` | | panels left out of the main view, of `deck,lanes,uncommitted,system`, comma-separated; written by Settings ▸ Panels. The claude table is the view itself and cannot be hidden |
| `DASHBOARD_HINTS_ROW_DESC` | `on` | draw the dim description under a menu's cursor row, and the one a submenu draws under its own title; `off` reserves no line for either, so the panel is shorter |
| `DASHBOARD_HINTS_MENU_LINE` | `on` | draw the `↑↓ pick · enter choose · esc close` line inside a menu panel. `off` drops it — **except** while a notice is showing, when the line comes back for its eight seconds carrying the notice |
| `DASHBOARD_HINTS_FOOTER_KEYS` | `on` | draw the key list under the main view (`q quit  r refresh  R reload …`). `off` drops the legend only: the notice, the counts other views add to that line and the reset flourish still draw |
| `DASHBOARD_HINTS_TABLE_NOTES` | `on` | draw the parenthesised notes inside the tables — `(navigate by arrows)`, `(enter reclaims)`, `(f: all)`. All four are written by Settings ▸ Hints, and its **Expert mode** row moves them together |

```sh
# ~/.config/muxtopus/config
MUXTOPUS_HOME="$HOME/.code"
WATCHDOG_SOFT_PCT=70

# ~/.config/muxtopus/profiles/work.conf
MUXTOPUS_HOME="$HOME/.code/work/.muxtopus"   # its own home
WATCHDOG_SOFT_PCT=60
```

`muxtopus -c` prints the effective configuration of an account (`muxtopus -c --profile=work` for another), every value with the layer it came from — `dashboard` and `profile-dashboard` for the two dashboard-written files.

Every file this tool writes — the installer's `config`, and the `profiles/<name>.conf` that creating an account seeds — lists **every key, commented out at its default**, with a line on what it does. Uncomment one to set it; leave it and a future default still applies.

## Taking effect

The watchdog re-reads by re-executing itself: on its own within one interval of either file changing, or right now on `claude-watchdog.sh [--profile work] --reload` (also `systemctl --user reload claude-watchdog[-work]`). The dashboard re-reads on `R`. Claude windows hold no setting and need nothing. Moving an account's folders is therefore a config edit plus a `mv`.

## The other files

Three more files are yours, seeded once by the installer and never rewritten:

| file | |
|---|---|
| `~/.config/muxtopus/options.md` | [the options table](schedules.md#the-options-table): the checkboxes `c` offers. `profiles/<name>.options.md` overrides it field by field for one account |
| `~/.config/muxtopus/prices.md` | the list prices [the insights view](stats.md) prices tokens at, one block per model, dated |
| `~/.config/claude-notify.conf` | the phone's backend and token, per machine, written by `claude-notify.sh --setup` ([Notifications](notifications.md)) |
{% endraw %}
