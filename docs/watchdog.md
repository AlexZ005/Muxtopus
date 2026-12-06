---
title: The watchdog
nav_order: 7
has_children: true
---
{% raw %}
# The watchdog

Poll loop, 30 s (`WATCHDOG_INTERVAL`), one daemon per account. It notices a window that stopped at a usage limit, waits for the reset, and types the continue prompt into that pane. Between passes it publishes what it saw — one row per session, a verdict per pending schedule entry, the window tree, the usage reading, a heartbeat — into its state directory, and the dashboard only reads.

```bash
claude-watchdog.sh --status            # the table it publishes
claude-watchdog.sh --dry-run           # one pass, act on nothing
claude-watchdog.sh --once              # one pass, for real
claude-watchdog.sh --check [name]      # resolve schedule entries, launch nothing
claude-watchdog.sh --check <slug>-     # ...every entry of a wave (a prefix ending in -)
claude-watchdog.sh --tree              # the window tree it keeps
claude-watchdog.sh --health            # what is wrong with the lanes, once; exit 1 if anything
claude-watchdog.sh --profile work ...  # any account
claude-watchdog.sh --on | --off        # arm / disarm (or `w` on the dashboard)
claude-watchdog.sh --reload            # re-read the config now (a newly installed release needs no reload: updates.md)
```

It is a `systemd --user` unit where systemd exists (`claude-watchdog.service`, `claude-watchdog-work.service`), otherwise a plain background process. That process's pid file is `muxtopus-wd.pid` in `$XDG_RUNTIME_DIR` when that directory is yours, and in a private `/tmp/muxtopus-<uid>/` otherwise, which is what `su user` needs, since it keeps root's runtime dir. With lingering on it starts at boot; see [After a reboot](install.md#after-a-reboot).

## What a pass does

1. Reads every session file Claude Code keeps for this account and pairs each with its tmux pane, so every row knows its window, its context, what it spent and how long it has been idle.
2. Captures every **idle** pane once and reads the text: a usage-limit banner makes the window `limited` with its reset time; a permission or trust prompt seen on two consecutive passes makes it `waiting` (`needs you` on the dashboard, a message on the phone).
3. When armed, prompts a `due` window — one whose reset time has passed — with the continue message, once per limit. It never types into a window that is working.
4. Judges every pending [schedule entry](schedules.md) and launches the due ones: the trust dialog, the readiness wait, one bracketed paste, a row in the tree, a log line naming which gate fired.
5. Writes the **window snapshot** — one row per window of the session, with its Claude session id, cwd, parent and launch flags — or, when the session is gone, freezes the last one instead of overwriting it, and says so once (log and phone). [Restore after a lost server](restore.md) is what that buys.
6. [Reports](#reports-to-the-parent) what is wrong with each lane to the window that spawned it — one line per parent — or to the phone when there is none.
7. Publishes the rows, the verdicts, the tree and the heartbeat; refreshes the usage reading when it is older than `WATCHDOG_USAGE_EVERY` minutes; every five minutes collects into [the stats ledger](stats.md); once a day asks whether there is a [newer muxtopus](updates.md); and sends what changed to [the phone](notifications.md).

Every action is logged with the reading that decided it. Disarmed, the panel still reports; nothing is sent to any pane.

## Limits

An `idle` window that hit a limit is prompted to continue once its reset time passes, once per limit. Measured twice: `autoContinueAtUsageLimit` does not resume after the 5-hour session limit, and `/loop` dies on its first refused wakeup — see [why this exists](index.md#why-this-exists).

> **Honest limitation.** Detecting a limit means reading the TUI's own banner out of the pane. That text is not an API, and a redesign upstream can change it. It has been wrong once already in a way worth knowing about: a limit resetting on the hour prints `resets 7pm` with no `:00`, and a pattern that required `H:MM` left every on-the-hour limit parked for hours while off-hour ones resumed correctly. The parser handles both now, and `--dry-run` will tell you what it currently sees.

**Weekly, model and "said so" stops are limits too.** Besides the session banner, a pane showing `You've hit your weekly limit · resets Oct 10, 5pm` or `You've reached your <Model> limit` reads `limited`. So does a window whose last turn ended saying it hit a limit, when a usage reading at 100 % within the hour corroborates it. Each is due at its reset, or earlier once a reading taken after the stop shows room again (a manual or early reset). Under the [budget guard](budget.md), the windows due after a reset are resumed in **waves**, release first. A window with a context over 250 000 tokens and an open handover is restarted **fresh** from the handover instead of resumed.

`space` on a dashboard row excludes one session (the checkmark becomes a dot); `--optout <id>` does the same from the shell, and a schedule entry's `watchdog: off` does it at launch. The choice lives in the watchdog's own file, so it holds whether or not the dashboard is open.

## Session monitoring: the wind-down bands

**Session monitoring** is a separate power with its own switch (`m`, `--monitor-on` / `--monitor-off`), off by default. The watchdog *restarts* a window that already stopped, which cannot lose anything. Monitoring speaks to a window that is still **working**, asking it to commit and write a handoff before the budget runs out — so it is opt-in on its own.

It is delivered through a `PostToolUse` hook (`claude-winddown-hook.sh`), so it reaches a session mid-turn without typing into a pane that is busy composing. Two bands, as a share of the session budget:

| band | default | what the session is told |
|---|---|---|
| soft | past `WATCHDOG_SOFT_PCT` (65 %) | stop spawning subagents |
| hard | past `WATCHDOG_HARD_PCT` (85 %) | checkpoint: commit what you have, write the handoff, and stop |

**The hard band only fires when it buys something** — a context bigger than `WATCHDOG_FRESH_CTX` (150,000 tokens), so restarting fresh from a handoff beats carrying on, or a weekly budget above `WATCHDOG_LOWPRI_WEEK` (40 %) so `/low-priority` cannot carry the session through. Otherwise the window is left to reach the limit banner, which costs nothing.

Under the [budget guard](budget.md#priority-classes) both lines move with the window's `priority:` class: release +10, p1 0, ops −5, p2 −10. A p2 or ops lane is told to checkpoint at its hard line whatever its context. While the guard is on, the bands judge its session **estimate** rather than the last reading, which can be an hour old.

The session is never told *why*. It receives an instruction, not a budget negotiation; the reasoning is logged instead: the dashboard's WOUND column says when a window was last asked to wrap up, and the log carries the reading that decided it. `monitor: off` on a schedule entry, or the second switch in a row's menu, exempts one session.

### Resuming a wind-down

A hard wind-down is an instruction to **stop**, and for a long time nothing started the window again. The restart path above fires only for a pane whose text says `hit your session limit`, and a window that stopped *because it was told to*, before it ever reached the limit, never prints that banner; the wind-down writes no schedule entry either. The one mechanism that would resume it keyed off a condition its own directive guaranteed would never occur.

Measured on 2026-09-20: window `muxtopus-updates` was wound down at band 2 at 12:25 for the budget window resetting at 12:45, stopped at 12:32 with an open handover saying "Resume after the session reset", and was still idle at 13:10 with nothing due to touch it. `stranded` would eventually have *reported* it after two hours; reporting is not resuming.

So the hard band now arms its own resume. A session gets the same continue message the limit path sends — once, under the same `prompted` ledger — when **all** of these hold:

- it was wound down at **band 2** (band 1 is a note about style; the window keeps working through it);
- it is **idle** now, with a pane to type into — never one that is working, and never a background job;
- the **budget window recorded with the wind-down has come back** (`now ≥ epoch + 20 s`, the epoch being the quantized `session_reset_at` the directive named);
- its **handover is still open** — `STATUS-<slug>.md` exists and is not in `done/`. The directive told the worker to write that file and then stop, so an open one is the window saying there is more to do and a `done` one is `handover.sh done` having been run. A finished lane is never poked;
- it has not already been prompted for that budget window. The two paths key the window differently — the limit path by the epoch in the banner, this one by `session_reset_at` rounded to a quarter hour — so they are compared with a quarter hour of tolerance. Real limit windows are five hours apart, so the two can never both fire for one reset.

`--optout`, a **monitoring** opt-out taken since (the wind-down was the monitor's doing; taking the window out of its hands afterwards reads as "leave this one alone") and the global `w` switch all stop it, exactly as they stop the limit path.

**It is visible before it fires.** The state reads `resume due` on the dashboard and in `--status` from the moment the epoch passes, and `--dry-run` prints `WOULD-RESUME` in the action column. `WATCHDOG_WOUND_RESUME=off` turns the whole thing back into the old behaviour.

## Scheduled windows

The daemon is the only launcher: the dashboard's `c` flow, a hand-written entry and a `Schedule resume` from a row's menu all write a file into the schedules folder and the next pass opens it. The format, the fields and the verdicts are on [Scheduled windows](schedules.md); the two things the daemon decides are here.

### `at: reset` is two gates

An entry fires on whichever comes first:

1. **the budget reads fresh** — `session_pct <= 10`. A rolling five-hour window that has just rolled has no reset time at all, so a barely-touched budget is due on its own.
2. **the window rolled over** — `now >= session_reset_at + 20s`, whatever the budget then reads.

On an account with **no 5-hour limit** (`session_limit none` in `usage.tsv`, see [the dashboard's usage limits](dashboard.md#usage-limits-top-right)) neither gate has anything to read, and there is no reset to wait for: the entry is **due at once** (`due: this account has no 5-hour limit, so there is no session reset to wait for`), never `stalled`. A week at its limit still holds it, at the budget guard, like any other start.

The launch line names which one fired. A budget *reading* older than `WATCHDOG_USAGE_STALE` (default 180 min) cannot fire gate 1 — the bucket refills over five hours, so a three-hour-old percentage says nothing about now. The reset *epoch* is exempt: it is an absolute moment. An entry that cannot be judged at all — no usable reading — is `stalled`, drawn red, and the daemon asks for a fresh `/usage` probe (at most one per quarter hour) to clear it.

### States and tags

Each window has **one state** and **any number of tags**. The state is the one thing the window needs or is doing, and the watchdog acts on it: `due` is typed into, `needs you` pages the phone, `working` counts toward the budget cap. That is why it stays one word. Everything true *at the same time* goes in the **TAGS** column (`status.tsv`'s 21st field, comma separated, `-` for none). A lane can be `working` with `e2e,serve:5380`, or `done` with a `serve:5352` it forgot to stop.

<a id="asking"></a>**A question menu** (Claude Code's `AskUserQuestion`, or any selection menu whose last lines carry `Enter to select`) is neither idle nor stalled. It reads `needs you` while it is young and **`asking`** once the same question has sat unanswered for `WATCHDOG_ASK_MIN` (15). Then one line with the lane's name and the question's first line goes to the orchestrator — `mux-send orchestrator`, else the lane's parent window — and after `WATCHDOG_ASK_PHONE_MIN` (60) one message goes to the phone. Once each per question. Nothing is ever typed into such a window: the watchdog's own nudges skip it and [`mux-send`](orchestration.md) refuses it, because an Enter would pick an option. The ledger is `asking.tsv` in the state folder.

What `idle` used to hide, decided in this order:

| state | when |
|---|---|
| `error` | the turn ended on `API Error: …` |
| `paused` | a hard wind-down stopped it **before** the limit, and the budget window it was told about has not come back (it becomes `resume due` when it has) |
| `background` | the turn ended, but a tool shell it started is still running |
| `stranded` | as below |
| `stalled` | [below](#stalled): the same as stranded, at `WATCHDOG_STALL_MIN` |
| `orchestrating` | an open handover, and a pending entry names this window as its `window:` or `parent:` |
| `handed off` | an open handover: it stopped at a checkpoint |
| `done` | its handover is in `done/` |

`background`, `paused` and `error` come before `stranded` on purpose. Each is a window that *is* going somewhere. A lane two hours into a background test run used to go `stranded` and page the phone.

A stop at the limit banner reads **`limit hit`**: it was abrupt. That is the internal state `limited` with new words, so nothing that keys on it changes. `paused` is the controlled version of the same stop.

**The tags.** Most come from the window's **process tree**. An idle claude has no child processes; its tool shells are `bash -c source …/shell-snapshots/…`. So anything alive under one is a job the turn left running. Measured on 2026-10-07: one lane read `idle` while its tests ran, and one while it ran `gh run watch`. A wrapping shell is walked through, never matched: its own argv contains the whole command text, including commands that have not started yet.

| tag | when |
|---|---|
| `e2e` / `e2e-wait` | an `e2e-slot` holds a slot / is waiting for one (its child is `sleep 5`) |
| `test` | a test runner: `npm`/`pnpm`/`yarn` `test` or `e2e`, `vitest`, `jest`, `pytest`, `playwright test`, a `tests/test_*` script, `go test`, `cargo test` |
| `ci` | `gh run watch`, `gh pr checks` |
| `sleep` | a `sleep N` (N ≥ 20) poller |
| `job:<name>` | any other script or program a shell started, while the window is not working |
| `serve:<port>` | a dev server it owns. A server in a folder that ends in the lane's slug (`run-38-int-a`) is that lane's; otherwise the window whose folder is the longest prefix of the server's |
| `session` / `week` / `model` | which limit stopped it (with `limit hit`, `due`, `queued`, `paused`) |
| `asking` | its QUESTIONS file has no `ANSWERED` marker |
| `release` / `ops` / `p2` | its [priority class](budget.md#priority-classes), when not p1 |
| `compacting` | the pane shows "Compacting conversation" |

Reading the tree costs one builtin read of `/proc/<pid>/stat` per process per pass, and no new process.

Phone alerts follow the **state**. A tag can change every pass, so a tag alone never pages. Two combinations are worth an opt-in alert (`MUXTOPUS_NOTIFY_TAGS`, off by default): `e2e-wait` for over 30 minutes, and `done` or `handed off` with a `serve:` tag.

### `stranded`

Not a field: a **state** the watchdog publishes for a window, beside `working`, `idle`, `limited`, `waiting` and `due`. A lane is called `stranded` instead of `idle` when all of these are true:

- it is idle — not mid-turn;
- it has been idle for at least `WATCHDOG_STRANDED` minutes (default 120);
- it has an **open** handover — `handovers/STATUS-<slug>.md`, not one in `done/`, so there is unfinished work;
- and **no** pending entry in the schedules folder names it: not its slug, not the `resume-<slug>.md` the dashboard's "Schedule resume" writes, not an `after:` waiting on it, nor a `window:` or `parent:` that will open under it. A wave orchestrator that has ended its turn with its lanes and its integrate entry still pending under it is waiting for them, not stranded.

`idle` is a fact about the last turn — the same word for a lane that finished ten minutes ago and for one that stopped mid-phase three days ago with its handover half-written. Measured: four lanes sat at `idle 3d` with open handovers, nothing pending named any of them, and nothing anywhere said so.

**It is a fact shown to a human, never a trigger.** It is derived only from `idle`, and the restart path only ever acts on `due`, so a stranded window is never prompted by it; the cure is to write an entry for it (or mark the handover done). `WATCHDOG_STRANDED=0` turns it off. One log line when a window becomes stranded and one when it stops being stranded — not one per pass. It is also one of the things [the phone is told](notifications.md).

### `stalled`

The fifteen-minute version of `stranded`, and the one that matters overnight. Measured on 2026-10-22: lanes 50-ar, 51-edit and 51-surface each queued a background e2e job and ended the turn to wait for it. Claude Code compacted them while idle ("Compacted while idle"), and the task notification that should have woken them never came. Each sat 20–30 minutes at an empty prompt, handover open, nothing running, until the orchestrator typed into it by hand. `stranded` would have said so after two hours, on a dashboard nobody watches at night.

A window reads `stalled` when all of these hold:

- it is idle at its own prompt — not working, not `waiting` at a question;
- for at least `WATCHDOG_STALL_MIN` minutes (default 15);
- with an **open** handover, and no pending entry naming it or opening under it (stranded's rules);
- and **nothing running for it**: no live tool shell (that is `background`), and no `N shell(s)` in Claude Code's footer. The footer is Claude Code's own count of background shells, read from the last two lines of the pane; the `← 1 agent` beside it is on every pane, working or not, and is not read.

A lane legitimately waiting on its own job is therefore `background`, not stalled. Past `WATCHDOG_STRANDED` the same window reads `stranded`. `WATCHDOG_STALL_MIN=0` turns it off.

Not to be confused with the **entry** verdict `stalled` in `sched-why.tsv` (an entry the scheduler cannot judge, [`MUXTOPUS_NOTIFY_STALLED`](notifications.md#alerts-when-lanes-silently-stop)): that one is about a schedule entry; this one is about a window.

<a id="relaunch"></a>
### Relaunch at the context cap

A lane that reaches its context cap writes a `resume here (rN): …` line into its handover and stops. Once its window has been idle `WATCHDOG_RELAUNCH` minutes (5) the watchdog does what a person did by hand: writes `<entry>-rN.md` beside the entry the window came from (same header, `status: pending`, no `after:`, the body prefixed with where to continue), commits what was left uncommitted ([`WATCHDOG_WIP_COMMIT`](configuration.md)), closes the old window and logs both. The new entry launches in the same pass if the budget and memory guards allow it.

It does this only when all of these hold: the handover is open and has the `CHECKPOINT for relaunch` marker, or the window's context is over `WATCHDOG_FRESH_CTX`; the `N` is above the run the window already is; nothing is running in it and nothing is being asked; no pending entry and no `-rN` file for the lane exists; and the lane has a schedule entry to copy. `relaunch: off` in the entry's header opts a lane out. After **8** relaunches the window reads [`asking`](#asking) instead, and the orchestrator, then the phone, are told.

## Reports to the parent

Every state on this page is published, and the dashboard draws it — for a person who is looking. With eight lanes running unattended nobody is, and the window that spawned them is an orchestrator that could act on one sentence. The tree already records that window as each lane's **parent**. So once a pass, after the states and the schedules are judged, each parent is typed **one line** naming what is wrong with its lanes:

| kind | when | repeated |
|---|---|---|
| `stalled` / `stranded` | the state — idle at its prompt, handover open, nothing running | yes |
| `prompt` | the state is `waiting` (`needs you`): a question nobody answers | yes |
| `limit` | its reset passed more than `WATCHDOG_STALL_MIN` ago and it has not resumed — `due`, `queued` or `resume due` that long, or still at the banner after the continue message was typed | yes |
| `finished` | the state is `done` and the window is still open | once |
| `e2e` | an `e2e-slot` run has held a slot longer than `WATCHDOG_REPORT_E2E_MIN` (300 min). Timed from when the run's command started, not from when it began queueing | yes |
| `bgidle` | a lane idle at its prompt longer than `WATCHDOG_REPORT_BG_MIN` (60 min) with a tool shell still running (state `background`, footer "1 shell"): not a stall, but not unlimited either | yes |
| `e2ewait` | a lane has waited longer than `WATCHDOG_REPORT_E2EWAIT_MIN` (60 min) for an e2e slot (this host's lanes; not in `--health`) | yes |
| `memory` | the [memory guard](#the-memory-guard) has held entries longer than `WATCHDOG_REPORT_MEM_MIN` (30 min); told to the window each held entry would open under | yes |
| `unit` | a systemd unit named in `hosts.conf` `watch_units` has failed `WATCHDOG_REPORT_UNIT_FAILS` (4) runs in a row ([failing units](#failing-units)); told to `WATCHDOG_REPORT_UNIT_PARENT`, else the phone | yes |

The line reads like this, and says it is not the owner speaking:

```
MUXTOPUS watchdog (00:12), a machine report for theprototype-41, not the owner: 2 problem(s) with your lanes -- stalled 51-edit (claude:21): idle 22m at its prompt, handover open, nothing running; finished 50-ar (claude:18): finished (its handover is in done/), window still open. Act on it (nudge, answer, close or re-plan); claude-watchdog.sh --health lists them.
```

- **Deduped per (kind, window)** in `reports` in the state directory; a problem still true is said again after `WATCHDOG_REPORT_REPEAT_MIN` (60), with `(still, since HH:MM)`. One that ends is forgotten, and comes back as new.
- **Typed** with `send-keys -l` and then a separate `Enter`: text and Enter in one call stay unsent in the prompt (measured 2026-10-11).
- **Never into a parent that cannot take it**: one at a question prompt (the Enter would answer it), at a limit, `queued`, `paused` or `resume due` (a typed line would start a turn the budget is being saved from), an opted-out session, a parent whose window is gone — including one whose recorded pane now belongs to another window, as it can after a tmux restart reissues pane ids — or any parent while the watchdog is disarmed or in `--dry-run`, which prints `WOULD-REPORT` instead. A **working** parent is fine: Claude Code queues a line typed during a turn.
- **Otherwise the phone**, through the [notification channel](notifications.md), for the kinds the phone has not already heard: `stalled`, `limit`, `e2e`, `memory`, `unit`. `finished`, `prompt` and `stranded` have alerts of their own (`MUXTOPUS_NOTIFY_DONE`, `_WAITING`, `_STRANDED`), so with no parent they are only logged.
- `WATCHDOG_REPORT=notify-only` sends everything to the phone and types into no pane; `off` reports nothing (the states are still published).

**`--health`** asks the same questions once, reads what the last pass published, sends nothing and writes nothing: a table of KIND, WINDOW, PARENT, how long, when it was reported (or `in 9m`, or `phone has it`), and the detail — plus a line when the daemon itself has stopped passing. It exits 1 while anything is wrong and prints `all good` and exits 0 when nothing is, so an orchestrator or a cron line can ask it.

### Failing units

A timer that fails every run is "failed" between runs and silent otherwise: no lane stalls, no window waits, and nothing above sees it. So a machine's own services can be named in `hosts.conf`, per host, with `[local]` for this machine:

```
[local]
watch_units = backup-poll

[pc]
watch_units = nightly-fetch, sync-probe.service
```

Every five minutes the watchdog reads each one's user journal on that machine (`journalctl --user -u <unit>`, the last 7 days, over the host's ssh like the rest of its pass) and counts the runs that failed **in a row**: systemd's own `Failed with result` is a failure, `Deactivated successfully` or `Finished` a success, which resets the count. At `WATCHDOG_REPORT_UNIT_FAILS` (4, an hour of a 15-minute timer) it is a `unit` report:

```
unit nightly-fetch: failed 196 runs in a row on pc since 11-29 17:19 (last success 11-29 16:50): fatal: bad object refs/remotes/origin/main
```

The line names the last error the run wrote (a `fatal:` first, then an `error`, then the exit line), and says when a run is under way, so a unit that was just fixed reads as fixed-and-running, not as still broken. It goes to `WATCHDOG_REPORT_UNIT_PARENT` (a window's tree slug) when that window can hear it, else to the phone, and is repeated like the others; one that recovers and fails again later is new. `--health` lists it with the host. A machine without `journalctl` (a Mac) reports nothing for its units, and a host that has not answered for 30 minutes is not judged on what it said before.

### Two opt-in actions

- **`WATCHDOG_NUDGE_STALLED=on`** types a stalled lane one line, once per stall episode: its background job has ended, read its output or log and continue from the handover's next step. The report says it did (`-- nudged it`) or why not (`-- not nudged: …`). Never a lane with an unanswered QUESTIONS file — it is waiting for an answer, not a job — never one opted out, and a nudge starts a turn, so the [budget cap](budget.md) holds it the way it holds a launch.
- **A lane at its context cap is never typed into.** When its handover says `CHECKPOINT for relaunch` (in its last eight lines, or its first five), the lane stopped on purpose so that a fresh window can pick it up, and any text typed into it would start a turn in the context it stopped to leave. Instead of `stalled`, its parent hears `checkpoint <slug>` once (the phone, when it has no parent), and the lost-notification nudge (`WATCHDOG_DONE_NUDGE`) passes it by.
- **`WATCHDOG_CLOSE_FINISHED=N`** closes a `done` window once it has been idle N minutes, under the sweep's [closure rule](orchestration.md#the-closure-rule): its handover is in `done/` (re-read at the moment of closing), no pending entry names it in `window:`, `parent:` or `after:`, and no child window of it is still open. The log line names the `claude --resume <id>` that brings it back. `off` by default — it is the one action here that cannot be taken back.

**`WATCHDOG_DONE_NUDGE=N`** (default `5`, `off`) is the one nudge that is on by default, because the lane asked for it: a run wrapped in [`mux-done run`](orchestration.md#long-runs-typing-into-a-lane-and-pre-flight) that ended N minutes ago, in a window idle at its prompt since BEFORE it ended (so no turn — no notification — has started since), is typed its summary line, once; the marker becomes `.nudged`. A window that had a turn after the run ended heard about it, and its marker becomes `.seen` untyped. The same gates as the stall nudge: at its prompt, not asking, not opted out, inside the budget.

**`WATCHDOG_WIP_COMMIT`** (default `on`, `off`) commits a lane's work in progress before it is asked to. At the hard budget band the lane is told "Budget checkpoint: land the step you are on now and commit it …" — and whether it gets to depends on how much of the window is left. So the watchdog first runs `git add -A && git commit -m "wip: <slug> checkpoint"` in the worktree the window's folder is in, on the branch checked out there, and then sends the request; a lane that stopped at its context cap (`CHECKPOINT for relaunch`) gets the same commit once, when its parent is told. It commits and does nothing else — no push, no amend, no branch switch — and only where a commit cannot hurt: not on a default branch (`main`, `master`, origin's HEAD, `init.defaultBranch`), not on a detached HEAD, not in the middle of a merge, rebase, cherry-pick, revert or bisect (a commit there would conclude it), not on a `release/*` branch, not while the index is locked, and only for a window with an open handover. It also refuses, whole, when an **untracked file that is not ignored looks like a secret** — `.env*`, anything under a `certs/` folder, `*.key`, `*.pem`, `*token*`, `*npmrc*`, `id_*`, in any folder and any case — because `git add -A` would stage it, and a fresh worktree is routinely handed a `.env` and certificates nobody meant to commit. Nothing is staged then, not even the harmless files, and the log names the pattern and the count, never a file's content (`no wip commit for <slug> …: 2 untracked file(s) … look secret (pattern: .env* certs/)`); an ignored `.env` is no obstacle, and a tracked one is the repository's own decision. A clean tree is left alone and not logged; every other outcome is one log line (`wip commit for <slug> …: committed <sha> on <branch>` or `no wip commit for <slug> …: <why>`). The repository's hooks run, under a time limit; a failed hook leaves the changes staged and says so. On a machine with no git identity the commit is made as "muxtopus watchdog".

**`WATCHDOG_LOST_RUN_NUDGE`** (default `on`, `off`) is its counterpart for a run that never finished: a `mux-done run` whose process is gone with no marker — Claude Code's [low-memory reaper](orchestration.md#long-runs-typing-into-a-lane-and-pre-flight) stops idle sessions' background shells and tells the agent not to restart them until asked — is renamed `.lost`, and the lane is typed one line through `mux-send` asking it to requeue the same command, with the command; again after `WATCHDOG_LOST_RUN_COOLDOWN` minutes (default 30) if the label was not started again, `WATCHDOG_LOST_RUN_RETRIES` times in all (default 2; `0` asks nothing and tells the parent at once), then never. Each ask is a line in `<label>.tries` beside the `.lost` file — when, which ask of how many, which loss — and `mux-done list` prints them under the lost run; `mux-done retry <label>` starts the same command again by hand, in its folder, without waiting for the cooldown. A label lost twice, or a last line that went unanswered for the cooldown, is reported to the parent as `lost-again` (the phone when no parent can hear). `--health` lists every lost run (`lost`, "the lane's"), and the window's TAGS read `lost`. Gates: not at a question, a limit or paused, not opted out, inside the budget, its handover not in `done/`; a working window is fine (the line is queued). With `off` nothing is typed and `--health` still lists it.

A finished lane no longer counts toward the [budget cap](budget.md) even while its pane still reads `working`: what is left of its turn is the closing summary. Measured 2026-10-22: finished lanes kept their windows and queued entries were held behind them.

### The memory guard

A lane window is a claude process (about 450 MB) plus whatever it starts, and a lane that runs proofs starts a dev server and a browser. In one round on a 29 GB machine, twelve lanes each left a vite server running and swap filled. Every window opened after that made things worse.

So before an entry launches, the daemon reads `/proc/meminfo`. While memory is **low**, an entry that is due is **held**, not launched:

- **low** means `MemAvailable` is under `WATCHDOG_MEM_MIN_GB` (default 4 GB), **or** more than `WATCHDOG_SWAP_MAX_PCT` (default 80 %) of swap is used;
- it **recovers** at 0.5 GB above the minimum **and** 2 points under the swap limit, so a machine sitting on the line does not flip every pass and launch one more window each time;
- a held entry's verdict is `held`, drawn red in the schedules tab, with the sentence `held: memory -- 3.1 GB available, under WATCHDOG_MEM_MIN_GB=4; …`. `--check` prints `HELD`. An entry still waiting for its time or its `after:` keeps that verdict, which is the more useful one;
- the deck panel on the dashboard carries a red **`MEMORY LOW · new windows held`** badge for as long as it lasts;
- one log line when it trips and one when it recovers; the phone is told once and "cleared" once, under `MUXTOPUS_NOTIFY_TROUBLE`;
- held entries launch **by themselves** on the first pass after memory recovers. Nothing has to be pressed.

`c` on the dashboard writes an ordinary entry, so it is held too. `WATCHDOG_MEM_GUARD=off` turns the guard off; the daemon re-reads its config within one pass. A `/proc/meminfo` that cannot be read holds nothing, and the published state says `unknown`.

The [budget guard](budget.md) holds entries the same way, for the usage budget instead of memory: `held: budget -- …`.

Swapped pages stay in swap until they are touched, so swap can read high long after the pressure has gone; the held sentence names both keys, and `WATCHDOG_SWAP_MAX_PCT=100` turns that half off.

**Stopping dev servers (opt-in).** `WATCHDOG_MEM_STOP_DEV=N` also tells the N **newest** lanes that still run a dev server to stop it. The directive goes through the same `PostToolUse` hook as a wind-down, once per session per low-memory episode, and never to a session opted out of monitoring. A server belongs to the session whose working folder is the *longest* prefix of the server's, so a planning window in a parent folder never takes a server from the lane that owns it. While memory stays low, the N newest lanes that *still* own a server are asked each pass, so a lane that complied makes room for the next-newest. `0` (the default) tells nobody. For starting a server only when needed, see [`lane-dev`](orchestration.md#dev-servers-on-demand-lane-dev).

## The window snapshot

Every pass the session is there, `windows.tsv` is rewritten: one row per window of the account's tmux session, in index order, with the window's name, cwd, pane, the Claude session id in it, its parent slug from the tree, and the model, effort and permission mode it was launched with (read from the claude process's own command line, else from the schedule entry that opened it).

A pass that finds **no session** never writes an empty snapshot. The live file becomes `windows.last.tsv`, headed with the time the loss was noticed and the time the session was last seen; one log line says so; one alert goes to the phone under `MUXTOPUS_NOTIFY_SESSION`, keyed on the last-seen time so it is said once per loss and "cleared" when a session is back. `WATCHDOG_RESTORE=auto` makes the daemon run `muxtopus -d` there and then, which restores the windows. Everything else — the offer at start, `muxtopus --restore`, what a window comes back as — is on [Restore after a lost server](restore.md).

## The usage probe

Claude Code has no usage subcommand and no file holding live limit state, so `claude-usage.sh` starts a throwaway session on the account, sends `/usage`, scrapes the pane and kills it — about four seconds, no turn taken, no completion tokens. The watchdog runs it every `WATCHDOG_USAGE_EVERY` minutes (60) and on a `stalled` verdict; the dashboard's `u` runs it when the reading is older than `CLAUDE_USAGE_MAX_AGE` (20). Every reading is stamped with the time it was taken and appended to `usage.log`, and a failed read leaves the last good numbers alone and says `stale`.

**A panel without the 5-hour block is a reading.** Some accounts have no 5-hour limit at all; their `/usage` shows the week alone. The probe waits for either heading, and the parser writes `session_limit none` (empty session fields, never `0 %`) instead of failing — before this, every read on such an account failed as "no usage panel appeared" while the cache kept showing a day-old week. With `none`, nothing here acts on the session budget: no `at: reset` wait, no session hold or checkpoint test under the [budget guard](budget.md), no session band in the wind-down or the limit alerts. The week governs exactly what it governs on any account. The limit is judged on every read, per account, so an account that gets it back is gated on it again from the next read; the change is logged once to `usage.log` and sent to the phone once.

The probe is a tmux session, and a tmux session does not inherit the environment of whatever created it, so the account is handed in explicitly — the [one rule](accounts.md) every launcher here follows.

## What it publishes

All of it in `~/.local/state/claude-watchdog[-<account>]/`, read by the dashboard and by nothing else that forks:

| file | |
|---|---|
| `status.tsv` | one row per session: id, window, pane, context, state, reset, what was spent, model, idle seconds, cwd, wound-at, opt-outs, pid, and the last thing it said — the first 80 characters of its last text, on one line, or `-` when there is no transcript to read (`--status` prints it as `SAID`) |
| `sched-why.tsv` | one verdict per pending entry: `due` · `waiting` · `blocked` · `stalled` · `held`, with its sentence |
| `memory` | the [memory guard](#the-memory-guard)'s last reading: epoch, available kB, swap %, `ok`·`low`·`off`·`unknown`, since when, and why |
| `tree.tsv` | the window tree: slug, parent, window id, pane id, launched-at, entry file |
| `windows.tsv` | the window snapshot, rewritten every pass the session is there; `windows.last.tsv` is the frozen one after a loss, `windows.restored.tsv` / `windows.declined.tsv` what became of it |
| `usage.tsv` | the last usage reading and when it was taken |
| `repos.tsv` | the working trees under `~/.code` with something to lose — dirty, or ahead of their upstream: path, name, changed files, branch, ahead, behind. Ahead and behind are against the **last fetch** (the watchdog never fetches), and `-` — never `0` — for a branch with no upstream or a detached HEAD |
| `heartbeat` | proof of life; the dashboard calls it "watchdog not running" past 75 s |
| `enabled`, `monitor` | the two switches |
| `optout`, `monitor-optout` | the session ids excluded from each |
| `prompted`, `wound` | which limit each session was last prompted for, and when each was last asked to wrap up |
| `notify/` | what the phone has already been told, so nothing is said twice |
| `reports` | what each parent has been [told](#reports-to-the-parent), and when: `kind:window:pane`, first seen, last sent |
| `log`, `usage.log`, `notify.log` | the record: every action with the reading that decided it |

The [release check](updates.md) is the one thing on that list it does **not** keep here: there is a single installed tree, so its answer lives in `~/.local/state/muxtopus-update/` with no account suffix, and whichever account's daemon gets there first does the asking.
{% endraw %}
