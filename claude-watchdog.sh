#!/usr/bin/env bash
# claude-watchdog.sh -- notice a Claude window that stopped at a usage limit,
# and prompt it to carry on once the limit has reset.
#
#   claude-watchdog.sh --once        one pass, act if due
#   claude-watchdog.sh --dry-run     one pass, print what it WOULD do
#   claude-watchdog.sh --daemon      poll forever (the systemd unit uses this)
#   claude-watchdog.sh --status      print the state table it publishes
#   claude-watchdog.sh --tree        the window tree this scheduler keeps
#   claude-watchdog.sh --health      what is wrong with the lanes, once (exit 1 if anything)
#   claude-watchdog.sh --restore [F] rebuild the windows of a frozen snapshot
#                                    (windows.last.tsv, or F) in the session
#   claude-watchdog.sh --check [NAME] resolve schedule entries; launch nothing
#                                    (NAME is a file, a basename or a slug;
#                                     one ending in '-' that is none of
#                                     those checks every entry it prefixes;
#                                     add --body to see the exact paste)
#   claude-watchdog.sh --sync-inputs ENTRY  copy a host: entry's declared inputs:
#                                    to its host (never a private path)
#   claude-watchdog.sh --on|--off    enable/disable acting (the dashboard's 'w')
#   claude-watchdog.sh --optout ID   never prompt that session (dashboard: space)
#   claude-watchdog.sh --optin ID    undo it
#   claude-watchdog.sh --profile work ...   drive a second account
#   claude-watchdog.sh --reload      make the running daemon re-read everything
#   claude-watchdog.sh --install     install + start the systemd user service
#   claude-watchdog.sh --uninstall   stop and remove it
#
# SETTINGS come from ~/.config/muxtopus/config and, for a named account,
# ~/.config/muxtopus/profiles/<name>.conf -- the WATCHDOG_* keys listed in
# profile.sh. The daemon notices an edit to either file within one interval
# and re-executes itself; --reload (or systemctl --user reload) does it now.
#
# WHY THIS EXISTS. `autoContinueAtUsageLimit` is set in ~/.claude/settings.json
# and does NOT resume after the 5-hour session limit -- measured twice on this
# machine, the second time under clean conditions: a session started fresh on
# 2.1.260 with the setting armed at launch hit the limit at 09:42, the limit
# reset at 12:40, and it was still idle at 13:39. In both cases the transcript
# records the limit as a `<synthetic>` assistant message with `read=0` and the
# turn marked done -- the CLI ENDS the turn rather than parking it, so there is
# nothing left for auto-continue to resume. `/loop` has the same hole from the
# other side: a refused turn never reaches the call that schedules the next
# wakeup, so one refusal kills the loop permanently.
#
# So the only thing that reliably restarts the work is something OUTSIDE Claude
# Code. That is this.
#
# IT COSTS NO TOKENS TO WATCH. Everything here is bash reading local files and
# tmux panes; nothing calls the API. The only tokens spent are the ones your
# session spends when it is prompted to continue -- which is the whole point.
set -uo pipefail

# THE ACCOUNT PROFILE. One watchdog per Claude account: this instance watches
# exactly one config dir, keeps its own state, and drives its own tmux session.
# Two independent stacks beat one daemon reasoning about two accounts, because
# every figure it judges a session against -- the session budget, the weekly
# budget, the reset time -- is PER ACCOUNT, so a shared daemon would carry two
# of everything anyway and could still hand one account's reset time to the
# other account's window.
#
# Selected by --profile NAME, else inherited from CLAUDE_CONFIG_DIR, else the
# default account, whose paths are byte-identical to what they always were.
# The arguments as given, kept for the daemon to re-exec itself with.
_ARGV=("$@")
# Where this checkout is, for the one path the worker is told to run: a
# fresh install lives in ~/.local/lib/muxtopus, not ~/.code/scripts.
WD_SRC="$(dirname "$(readlink -f "$0")")"
. "$WD_SRC/profile.sh"
if [ "${1:-}" = "--profile" ]; then
  [ -n "${2:-}" ] || { echo "--profile needs a name" >&2; exit 2; }
  mux_use_profile "$2"; shift 2
fi
mux_export_config_dir
mux_tmux_env
# THIS DAEMON NEVER NEEDS $TMUX. Every tmux call names its socket (mux_tmux),
# and a $TMUX inherited from whatever pane started it -- a nohup from a
# sandbox, a hand-run --once -- would be the one thing that could point a
# bare call at the wrong server. Dropped here, so a child (muxtelegram.py,
# claude-usage.sh, muxtopus -d) cannot inherit it either.
unset TMUX TMUX_PANE

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-watchdog$MUX_SUFFIX"
ENABLED="$STATE_DIR/enabled"
# HAS THIS INSTALL EVER DECIDED whether to arm? Written by --on, --off and the
# daemon's own first start. Its ABSENCE means nobody has ever chosen, which is
# how a box the no-systemd path never armed is told apart from one somebody
# disarmed deliberately. See the daemon's first-start block.
ARMED_ONCE="$STATE_DIR/armed.once"
# Written once the live windows have had their ➥ markers taken off. See
# migrate_window_names.
NAMES_MIGRATED="$STATE_DIR/names.migrated"
STATUS="$STATE_DIR/status.tsv"
# ITS COLUMNS, NAMED ONCE for the two things that print them: --status, whose
# raw rows had no names at all until SAID made twenty of them, and --dry-run's
# table. SAID and then TAGS are last in the file and so last here: each was
# appended so that every reader of the shorter row keeps reading it.
STATUS_COLS=$'SESSION\tWINDOW\tPANE\tVER\tCONTEXT\tSTATE\tRESET\tACTION\tRESUMED\tSPENT\tCACHED\tOPTOUT\tMODEL\tIDLE\tJOB\tCWD\tWOUND\tMONOPTOUT\tPID\tSAID\tTAGS'
PROMPTED="$STATE_DIR/prompted"
LOG="$STATE_DIR/log"
MSGFILE="$STATE_DIR/message"
# Per-session opt-out, one session id per line. ABSENT MEANS ENABLED, so a
# session that has never been touched is covered without anyone opting in.
OPTOUT="$STATE_DIR/optout"
TOKDIR="$STATE_DIR/tokens"
REPOS="$STATE_DIR/repos.tsv"
USAGE="$STATE_DIR/usage.tsv"
# Every reading claude-usage.sh took, appended: the budget guard reads the
# observed rate and the manual weekly resets out of it.
USAGE_LOG="$STATE_DIR/usage.log"
# SESSION MONITORING is a SEPARATE power from the restart flag, and a separate
# switch. Restarting a window that already stopped cannot lose anything;
# telling a working window to wrap up changes what it is doing, so it is opt-in
# on its own and defaults to off.
MONITOR="$STATE_DIR/monitor"
# One file per session holding the single line to hand it. The hook inside the
# session reads it and DELETES it, so a directive lands exactly once.
DIRECTIVES="$STATE_DIR/directives"
# What we have already said, so a band speaks once per limit window:
#   sid <TAB> band <TAB> reset_epoch <TAB> when
WOUND="$STATE_DIR/wound"
# Per-session exemption from WIND-DOWNS, kept apart from the restart opt-out
# above because they are different powers: a lane can be safe to restart after
# a limit and still be one you never want interrupted mid-turn. ABSENT MEANS
# ENABLED, so a new session is covered without opting in.
MON_OPTOUT="$STATE_DIR/monitor-optout"
# SCHEDULED WINDOWS live outside the state dir on purpose: they are the user's
# hand-editable orders, not this daemon's bookkeeping. One .md per window to
# open; templates/ holds prompt bodies. The dashboard renders the folder and
# marks what it cannot parse as corrupted; this side simply skips those.
SCHEDULES="$MUX_SCHEDULES"
# THE LONGEST A SLUG MAY BE -- the lane's name as a window, a handover file and
# a tree row. Must match dashboard/naming.py MAX_SLUG (and muxstats.py's copy);
# tests/test_slug_limit.py greps all three and fails if they disagree. It was
# 22 until a wave's `<orchestrator>-<lane>` names ran out of room: the live
# tree.tsv held three slugs at exactly 22, one of them cut in silence from
# dash-menus-layout-engine.md. Read by sched_sanitise and sched_slug_warn only.
MAX_SLUG=32
# HANDOFFS LIVE OUTSIDE THE REPO, one folder per account. They used to be
# written as STATUS-<window>.md into the working tree, which put a scratch file
# under version control and -- once a second account works the same tree --
# lets two windows of the same name overwrite each other's handoff. A finished
# one is MOVED to done/ by handover.sh rather than deleted, so the record of
# what a lane did outlives the lane.
HANDOVERS="$MUX_HANDOVERS"
REPOS_AT="$STATE_DIR/repos.at"
# WHY EACH PENDING ENTRY IS NOT RUNNING, republished every pass:
#   file <TAB> verdict <TAB> reason <TAB> when
# verdict is due | waiting | blocked | stalled. It exists because the only
# answer this scheduler could give to "why has that not fired" used to be
# silence -- see sched_due. The dashboard renders it; the log carries the
# CHANGES, so a stall is one line rather than one line every thirty seconds.
SCHED_WHY="$STATE_DIR/sched-why.tsv"
# THE WINDOW TREE, one row per window this scheduler has opened:
#   slug <TAB> parent <TAB> window-id <TAB> pane-id <TAB> launched-at <TAB> file
#
# TMUX HAS NO WINDOW HIERARCHY. Windows are a flat, indexed list per session:
# there is no parent to set and nothing to collapse. So a tree has to be DATA
# kept beside the session plus a VIEW that renders it -- this file is the data,
# the dashboard is the view, and the flat list gets the cheap half of the
# benefit by keeping a subtree contiguous (see subtree_last_index).
#
# It is also the answer to "what did that window then DO": the pane id is here,
# so the dashboard can sample the pane and the handover file rather than the
# scheduler having to follow the work it started.
TREE="$STATE_DIR/tree.tsv"
# PROOF OF LIFE, rewritten every pass:
#   epoch <TAB> sessions <TAB> pending <TAB> interval
# The log only records CHANGES, which is right for a log and useless for "is it
# alive": measured on this box, the last line was four days old while the daemon
# was polling every 30 seconds, and liveness had to be inferred from the mtimes
# of files it happens to rewrite. So it says so directly, and the dashboard
# renders it as "scanned 12s ago".
HEARTBEAT="$STATE_DIR/heartbeat"
# THE WINDOW SNAPSHOT (docs/restore.md), rewritten every pass the session is
# there, one row per window of $MUX_TMUX in index order:
#   #seen <TAB> epoch
#   window-id  index  name  cwd  pane-id  session-id  parent  model  effort
#   permission-mode  source  claude-pid
# A pass that finds NO session does not write an empty one: the live file is
# FROZEN as windows.last.tsv (header `#lost <noticed> <last-seen>`), which is
# what `muxtopus --restore` rebuilds the windows from. This daemon outlives
# the server -- a unit, or a nohup -- so it is the thing that remembers; on
# 2026-09-19 a kill-server typed into the wrong socket took every lane
# window and nothing could say what had been open.
SNAPSHOT="$STATE_DIR/windows.tsv"
SNAPSHOT_LAST="$STATE_DIR/windows.last.tsv"
# ...and the log gets one line an hour anyway, because the file above is the
# CURRENT answer and a log is the only thing that can answer "was it running at
# 4am". 0 turns it off.
HEARTBEAT_LOG_MIN="${WATCHDOG_HEARTBEAT_LOG:-60}"
# A row whose window is long gone stops being interesting; one whose window is
# gone but recent is still an answer to "has that finished yet".
TREE_KEEP=$(( 14 * 86400 ))
# The last time a missing usage reading made us ask for a probe. Bounded, or a
# permanently broken usage cache would start a throwaway session every pass.
SCHED_PROBE_AT="$STATE_DIR/sched-probe.at"
SCHED_PROBE_EVERY=900
# Working trees change far more slowly than sessions do, and each one costs a
# git fork, so the repo sweep runs on its own slower clock.
REPO_EVERY=120
# THE STATS LEDGER (docs/stats.md). muxstats reads what is new out
# of the transcripts into a ledger that outlives them -- Claude Code deletes a
# transcript after cleanupPeriodDays, so "everything to date" only exists if
# something keeps its own record, and it has to accrue with no dashboard open.
# A STAMP FILE, NOT A COUNTER: the daemon re-execs on a config edit and
# restarts with the machine, and a counter would begin again at zero each
# time while the stamp remembers. Five minutes, so a 30-second pass pays for
# a transcript walk twice an hour instead of a hundred and twenty times.
# A NEW RELEASE (mux-update.sh, docs/updates.md). The check has a clock of
# its own and, unlike everything else on this page, a SHARED one: there is a
# single installed tree, so the answer belongs to the machine and not to this
# account. The gate below is a read of that shared file with no fork in it;
# only a stale answer costs a process, once a day, and only for whichever
# account's daemon gets there first.
UPDATE_STATE="${MUX_UPDATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/muxtopus-update}/state"
STATS_AT="$STATE_DIR/stats.at"
STATS_EVERY=300
# Bounded, because this daemon's real job is restarting limited windows and a
# collector that hung would stop every pass queued behind it.
STATS_TIMEOUT=120
STATS_ERR="$STATE_DIR/stats.err"

DEFAULT_MSG="The usage limit has reset. Continue from where you left off."
INTERVAL="${WATCHDOG_INTERVAL:-30}"
# Minutes between /usage probes. Each one starts a throwaway claude process.
USAGE_EVERY="${WATCHDOG_USAGE_EVERY:-60}"
# A window is only prompted once per (session, reset) pair, so the grace is
# just insurance against a clock edge, not a retry cadence.
GRACE=20

# The bands, as a percentage of the 5-hour session budget.
SOFT_PCT="${WATCHDOG_SOFT_PCT:-65}"
HARD_PCT="${WATCHDOG_HARD_PCT:-85}"
# Above this context a window is cheaper to RESTART from a handoff than to
# carry, because every request re-reads the whole of it. It is also the test
# for whether a wind-down buys anything, which is why the hard band asks.
FRESH_CTX="${WATCHDOG_FRESH_CTX:-150000}"
# Below this weekly figure /low-priority is on the table: it continues NOW
# against the weekly budget instead of idling until the session resets.
LOWPRI_WEEK="${WATCHDOG_LOWPRI_WEEK:-40}"
# HOW OLD A BUDGET READING MAY BE and still decide anything. The session bucket
# refills over five hours, so a percentage read three hours ago says nothing
# useful about now -- and "the budget reads fresh" is a gate that OPENS a
# window, so it must not open on a figure that predates the work. The reset
# EPOCH is exempt: it is an absolute moment, and it stays true however old the
# row that carries it is.
USAGE_STALE="${WATCHDOG_USAGE_STALE:-180}"
# HOW LONG A LANE MAY SIT BEFORE NOTHING IS GOING TO TOUCH IT. A scheduled
# window that is idle this long with an OPEN handover and no pending entry
# naming it is reported as `stranded` rather than `idle`. MEASURED this week:
# four lanes sat at `idle 3d` with open handovers and nothing anywhere said so;
# `idle` is a fact about the last turn, `stranded` is a fact about the future.
# 0 turns it off.
STRANDED_MIN="${WATCHDOG_STRANDED:-120}"
# STALLED: THE SAME TEST AN HOUR AND THREE QUARTERS SOONER, and the one that
# matters overnight. MEASURED 2026-10-22: lanes 50-ar, 51-edit and 51-surface
# each queued a background e2e job and ended the turn to wait for it; Claude
# Code compacted them while idle ("Compacted while idle"), and the task
# notification that should have woken them never came. 20-30 minutes at an
# empty prompt, open handover, nothing running, until the orchestrator typed
# into each by hand. `stranded` would have said so after two hours, on a
# dashboard nobody watches at night. 0 turns it off.
STALL_MIN="${WATCHDOG_STALL_MIN:-15}"
# REPORTS TO THE PARENT (report_pass; docs/watchdog.md, "Reports"). The tree
# already knows which window spawned each lane, and that window is an
# orchestrator that can act on a sentence; the phone is where a report goes
# when there is no such window. MEASURED 2026-10-22 on this box: with eight
# lanes running unattended, every stall above was found by the orchestrator
# only when a human asked it to look. on | off | notify-only (the phone, never
# a pane).
REPORT="${WATCHDOG_REPORT:-on}"
# The same problem is said again at most this often while it lasts. A problem
# that ends and comes back is new, and is said at once.
REPORT_REPEAT_MIN="${WATCHDOG_REPORT_REPEAT_MIN:-60}"
# An e2e slot held longer than this is a run that is not finishing. MEASURED
# 2026-10-05: an --exclusive hold whose owner had moved on blocked every
# lane's e2e for 1.5 h. 0 turns this report off.
REPORT_E2E_MIN="${WATCHDOG_REPORT_E2E_MIN:-300}"
# Entries held by the memory guard for longer than this are reported to the
# windows they would have opened under: the guard releases them by itself,
# but only once somebody frees memory. 0 turns this report off.
REPORT_MEM_MIN="${WATCHDOG_REPORT_MEM_MIN:-30}"
# A lane idle at its prompt for longer than this with a tool shell still
# running (state `background`: "1 shell still running") is told to its parent,
# and so is an e2e-slot WAIT of that length: a lane can hold neither in a
# queue for hours unseen (MEASURED 2026-12-06: 77-cut-b waited 5 h 20 min for
# a slot behind exactly such a footer). 0 turns each of the two off.
REPORT_BG_MIN="${WATCHDOG_REPORT_BG_MIN:-60}"
REPORT_E2EWAIT_MIN="${WATCHDOG_REPORT_E2EWAIT_MIN:-60}"
# A SYSTEMD UNIT THAT KEEPS FAILING (units_pass): hosts.conf `watch_units`
# names them, per host and for [local]; this many failed runs IN A ROW is
# reported. MEASURED 2026-12-02: a lane host's 15-minute poll failed 196 runs
# in a row over three days after a crash left its clone with empty refs, and
# nothing told anybody -- the unit was "failed" between runs, which no pass
# read. 4 is an hour of a 15-minute timer: one bad fetch is not a report.
# 0 turns it off.
REPORT_UNIT_FAILS="${WATCHDOG_REPORT_UNIT_FAILS:-4}"
# The window (a tree slug) told about a failing unit; empty: the phone. A
# unit has no lane, so there is no parent to find in the tree.
REPORT_UNIT_PARENT="${WATCHDOG_REPORT_UNIT_PARENT:-}"
# OPT-IN, LIKE EVERY POWER HERE THAT STARTS A TURN NOBODY ASKED FOR: a
# stalled lane is sent one short line, once per stall episode.
NUDGE_STALLED="${WATCHDOG_NUDGE_STALLED:-off}"
NUDGE_MSG="Your background job has ended, but its notification did not reach you (this window has been idle with your handover open and nothing running). Read its output or log, then continue your brief from your handover's next step."
# A FINISHED RUN WHOSE NOTIFICATION WAS LOST (done_pass; mux-done's header).
# A lane opts in by wrapping the run in `mux-done run`; the line it left is
# typed into the window when the window has been idle since before the run
# ended, this many minutes after it ended. On by default because the lane
# asked for it by writing the marker. off turns it off.
DONE_NUDGE="${WATCHDOG_DONE_NUDGE:-5}"
DONE_DIR="$STATE_DIR/done"
# A RUN THAT WAS STOPPED BEFORE IT FINISHED (lost_pass; mux-done's header): a
# `mux-done run` whose process is gone with no marker. Its lane is typed ONE
# line asking it to requeue the same command, once more LOST_RENUDGE_MIN
# later if it has not, and a label lost twice is reported to the parent. On
# by default for the done nudge's reason -- the lane asked to be watched by
# wrapping the run -- and because Claude Code's own notice tells the lane NOT
# to restart it "until asked". off types nothing; --health still lists it.
LOST_NUDGE="${WATCHDOG_LOST_RUN_NUDGE:-on}"
# HOW MANY TIMES, AND HOW FAR APART. These were fixed at two lines thirty
# minutes apart, which is right for a reaped e2e rerun and too few for a run
# that dies on a cold start or a model download: such a lane needs a third
# ask, and one that is plainly broken needs none. RETRIES is the number of
# requeue asks typed for ONE loss of a label (0: none, the parent hears at
# once); COOLDOWN the minutes between two of them. Every ask is one line in
# <label>.tries beside the .lost, which `mux-done list` prints. Not a number:
# the default, said in the log once -- a typo must not turn the asks off.
LOST_RETRIES="${WATCHDOG_LOST_RUN_RETRIES:-2}"
LOST_RENUDGE_MIN="${WATCHDOG_LOST_RUN_COOLDOWN:-30}"
case "$LOST_RETRIES" in ''|*[!0-9]*) LOST_BAD="WATCHDOG_LOST_RUN_RETRIES='$LOST_RETRIES' is not a number: using 2"; LOST_RETRIES=2 ;; esac
case "$LOST_RENUDGE_MIN" in ''|*[!0-9]*) LOST_BAD="${LOST_BAD:+$LOST_BAD; }WATCHDOG_LOST_RUN_COOLDOWN='$LOST_RENUDGE_MIN' is not a number: using 30"; LOST_RENUDGE_MIN=30 ;; esac
# off, or minutes: a `done` window idle this long is closed, under the
# sweep's closure rule (report_close). off by default: closing is the one
# thing here that cannot be taken back.
CLOSE_FINISHED="${WATCHDOG_CLOSE_FINISHED:-off}"
# A question menu left unanswered: how long until the state reads `asking`
# and the orchestrator is told, and until the phone is. 0 turns each off.
ASK_MIN="${WATCHDOG_ASK_MIN:-15}"
case "$ASK_MIN" in ''|*[!0-9]*) ASK_MIN=15 ;; esac
ASK_PHONE_MIN="${WATCHDOG_ASK_PHONE_MIN:-60}"
case "$ASK_PHONE_MIN" in ''|*[!0-9]*) ASK_PHONE_MIN=60 ;; esac
# A lane that stopped at its context cap is relaunched fresh once it has sat
# idle this many minutes (off: never), at most RELAUNCH_MAX times.
RELAUNCH="${WATCHDOG_RELAUNCH:-5}"
case "$RELAUNCH" in off) ;; ''|*[!0-9]*) RELAUNCH=5 ;; esac
RELAUNCH_MAX=8
# THE LEDGER of what has been reported:  key <TAB> first-seen <TAB> last-sent
# A key is kind:window:pane. Rewritten every pass with only the keys still
# true, so a problem that ends is forgotten and comes back as new.
REPORTS="$STATE_DIR/reports"
# WHERE /proc IS. On Linux the real one. A Mac has none, so there it is a tree
# muxproc.py writes once a pass in the same format (proc_scan; muxproc.py says
# why files and not a second code path): every walk below reads $PROC and
# means the same thing on both.
if [ "${MUX_OS:-Linux}" = Darwin ]; then PROC="${MUX_PROC:-$STATE_DIR/proc}"; else PROC="${MUX_PROC:-/proc}"; fi
# What /proc/uptime says, as a file: a test makes every process older with it.
UPTIME_FILE="${MUX_UPTIME:-$PROC/uptime}"
# A HARD WIND-DOWN IS NOT A ONE-WAY DOOR. Band 2 tells a window to land its
# step, write a handoff and STOP -- and nothing here used to start it again,
# because the resume path fires only for a pane whose text says "hit your
# session limit", a banner a window that obeyed the directive never reaches.
# MEASURED 2026-09-20: window muxtopus-updates, wound at band 2 at 12:25,
# stopped at 12:32 with an open handover saying "Resume after the session
# reset", reset passed at 12:40, still idle at 13:10 with nothing due to touch
# it. `stranded` would eventually have REPORTED it; reporting is not resuming.
# off turns it back into today's behaviour.
WOUND_RESUME="${WATCHDOG_WOUND_RESUME:-on}"
# THE MEMORY GUARD (mem_check). A schedule entry that is due is HELD, not
# launched, while the machine is short of memory. MEASURED in round 33 on the
# Deck (29 GB): twelve lanes each left a vite dev server running and swap
# filled. Every new window then made things worse: one more claude plus
# whatever it starts. Held entries launch on their own once memory recovers.
# Whole gigabytes and whole percentages, because bash has no floats; 0 turns
# that half off (a swap limit of 100 does too).
MEM_GUARD="${WATCHDOG_MEM_GUARD:-on}"
MEM_MIN_GB="${WATCHDOG_MEM_MIN_GB:-4}"
SWAP_MAX_PCT="${WATCHDOG_SWAP_MAX_PCT:-80}"
# How many of the NEWEST lanes running a dev server are told to stop it when
# the guard trips. 0 (the default) tells nobody: a directive changes what a
# working window does, so like the wind-down it is opt-in.
MEM_STOP_DEV="${WATCHDOG_MEM_STOP_DEV:-0}"
# What the guard reads. A file, so a test can hand it a machine of any size;
# nothing but the tests sets it.
MEMINFO="${MUX_MEMINFO:-$PROC/meminfo}"
# ITS VERDICT, rewritten every time the schedules are judged, for the
# dashboard's badge:  epoch <TAB> avail_kb <TAB> swap_pct <TAB> ok|low|off|unknown
#                     <TAB> since <TAB> reason
MEMORY="$STATE_DIR/memory"
# Sessions already told to stop a dev server, once per low-memory episode:
#   sid <TAB> episode-start
MEM_TOLD="$STATE_DIR/memory-told"
# THE BUDGET GUARD (budget_check; docs/budget.md). The memory guard's twin for
# the USAGE budget. MEASURED on 2026-10-06, Max 5x: nineteen lanes started
# together after a reset spent 61% of the 5-hour window in about fifteen
# minutes -- a fresh or cold lane's first quarter hour costs a median 3.5% of
# that window, and 19 x 3.5 is 66. Every lane then stopped at the limit at
# once. So a launch is HELD past a cap of working windows, past a session
# line, when it could not reach a checkpoint before the budget runs out, and
# when the week is ahead of its pace; resumes after a reset go out in waves.
#
# THE NUMBERS COME FROM A PLAN PRESET (budget_preset), each one overridable on
# its own: an empty knob means "the preset's value". off holds nothing and
# leaves every wind-down exactly as it was before the guard existed.
BUDGET="${WATCHDOG_BUDGET:-on}"
BUDGET_PLAN_CFG="${WATCHDOG_BUDGET_PLAN:-auto}"
BUDGET_CKPT_MIN="${WATCHDOG_BUDGET_CHECKPOINT_MIN:-30}"
BUDGET_WAVE_MIN="${WATCHDOG_BUDGET_WAVE_MIN:-10}"
BUDGET_FRESH_CTX="${WATCHDOG_BUDGET_FRESH_CTX:-250000}"
BUDGET_PROBE_MIN="${WATCHDOG_BUDGET_PROBE_MIN:-15}"
# ITS VERDICT, `key <TAB> value` like usage.tsv, rewritten wherever the
# schedules are judged; the dashboard's Budget panel and --budget read it.
BUDGET_FILE="$STATE_DIR/budget"
# Every window the guard let START (a launch or a resume), for the cap and
# the waves:  epoch <TAB> kind <TAB> slug   (kind: launch | wave | resume)
BUDGET_STARTS="$STATE_DIR/budget-starts"
# Manual weekly resets recorded by hand (--budget-reset-spent), for the ones
# usage.log could not see:  epoch <TAB> note
BUDGET_RESETS="$STATE_DIR/week-resets"

mkdir -p "$STATE_DIR"
[ -f "$MSGFILE" ] || printf '%s\n' "$DEFAULT_MSG" > "$MSGFILE"

# ------------------------------------------------------------ the prompt box
# A PANE THAT IS WAITING FOR A KEYPRESS. MEASURED 2026-09-17: a lane sat 55
# minutes on Claude Code's "Dangerous rm operation on possibly-empty variable
# path ... Do you want to proceed?" -- under bypassPermissions, which does not
# cover that check -- and this file published it as `idle`, the same word as a
# lane that had finished. A prompt is not idle; it is a question.
#
# THE TEST, anchored at line starts so a transcript that merely QUOTES a prompt
# does not match: the LAST line beginning with ❯ must be a numbered option (an
# idle pane's last ❯ is its own input line), and one of these questions must
# sit above it. Border glyphs (│) may lead. Fixtures: tests/fixtures/prompts/.
PROMPT_QUESTIONS='Do you want to |Do you trust the files in this folder|Is this a project you created or one you trust|Would you like to proceed'
# The only first options a phone may choose. "Yes, and don't ask again",
# "Yes, allow all edits", "Yes, and auto-accept edits" change a POLICY, and a
# phone may approve one action, never a policy -- such a prompt is still told,
# but offered No and More only.
PROMPT_YES_LABELS='Yes|Yes, proceed|Yes, I trust this folder'

# prompt_scan TEXT -> 0 when TEXT ends at a prompt, setting
#   PROMPT_SHA   12 hex of the box from the question down, ❯ blanked (so a
#                moved cursor is the same prompt, a new prompt is not)
#   PROMPT_BOX   the last <=25 lines, what a message may quote
#   PROMPT_Q     the question line
#   PROMPT_YES   1 when option 1 is a plain yes
# Zero forks for a pane with no numbered option on it, which is nearly all.
prompt_scan() {
  local text="$1" out line
  PROMPT_SHA=""; PROMPT_BOX=""; PROMPT_Q=""; PROMPT_YES=0
  case "$text" in *"❯ "[0-9]". "*) ;; *) return 1 ;; esac
  out="$(printf '%s\n' "$text" | awk -v qre="$PROMPT_QUESTIONS" -v yre="$PROMPT_YES_LABELS" '
    { sub(/[ \t]+$/, ""); l[NR] = $0 }
    END {
      lead = "^([ \t]|│)*"
      for (i = NR; i >= 1; i--) if (l[i] ~ (lead "❯")) { last = i; break }
      if (!last || l[last] !~ (lead "❯ [0-9]+\\. ")) exit 1
      for (i = last; i >= 1 && i > last - 40; i--) if (l[i] ~ (lead "(" qre ")")) { q = i; break }
      if (!q) exit 1
      for (i = q; i <= NR; i++) if (l[i] ~ ("^([ \t]|│|❯)*1\\. ")) { lab = l[i]; break }
      sub("^([ \t]|│|❯)*1\\. ", "", lab); sub("([ \t]|│)+$", "", lab)
      e = NR
      while (e > last && l[e] ~ "^([ \t]|│|─|╰|╯)*$") e--
      print "Y " (lab ~ ("^(" yre ")$") ? 1 : 0)
      s = l[q]; sub(lead, "", s); sub("([ \t]|│)+$", "", s); print "Q " s
      for (i = q; i <= e; i++) { s = l[i]; gsub("❯", " ", s); print "S " s }
      b = e - 24; if (b < 1) b = 1
      while (b < q && l[b] ~ "^([ \t]|│)*$") b++
      for (i = b; i <= e; i++) print "B " l[i]
    }')" || return 1
  PROMPT_SHA="$(sed -n 's/^S //p' <<<"$out" | sha1sum)"; PROMPT_SHA="${PROMPT_SHA:0:12}"
  while IFS= read -r line; do
    case "$line" in
      "Y "*) PROMPT_YES="${line#Y }" ;;
      "Q "*) PROMPT_Q="${line#Q }" ;;
      "B "*) PROMPT_BOX+="${line#B }"$'\n' ;;
    esac
  done <<<"$out"
  PROMPT_BOX="${PROMPT_BOX%$'\n'}"
  return 0
}

# A SELECTION MENU NOBODY HAS ANSWERED (AskUserQuestion and its kin).
# prompt_scan knows four permission questions by their words; an
# AskUserQuestion asks anything at all, so it matched none of them. MEASURED
# 2026-12-05: a lane sat 3.7 h on such a menu, published as `idle`. The words
# that ARE fixed are the footer's, "Enter to select".
#
# ANCHORED AT THE BOTTOM: the footer must be one of the last three non-blank
# lines (a menu replaces the input box, so nothing is under it), and a
# numbered first option must sit above it -- a transcript that quotes the
# footer has an input box below the quote.
#
# menu_scan TEXT -> 0 when TEXT ends at such a menu, setting
#   MENU_Q     the question's first line
#   MENU_SHA   12 hex of question..footer with ❯ blanked, so a moved cursor is
#              the same question and a new question is not
menu_scan() {
  local text="$1" out
  MENU_Q=""; MENU_SHA=""
  [[ "$text" == *"Enter to select"* ]] || return 1
  out="$(printf '%s\n' "$text" | awk '
    { sub(/[ \t]+$/, ""); l[NR] = $0 }
    END {
      for (i = NR; i >= 1 && seen < 3; i--) {
        if (l[i] ~ /^[ \t]*$/) continue
        seen++
        if (l[i] ~ /^([ \t]|│)*Enter to select/) { f = i; break }
      }
      if (!f) exit 1
      for (i = f - 1; i >= 1 && i > f - 60; i--) if (l[i] ~ /^([ \t]|│)*(❯ +)?1\. /) { o = i; break }
      if (!o) exit 1
      i = o - 1
      while (i >= 1 && l[i] ~ /^([ \t]|│)*$/) i--
      q = o
      for (; i >= 1; i--) {
        if (l[i] ~ /^([ \t]|│)*$/ || l[i] ~ /^[ \t]*(─|☐|☒|←|●|⎿)/) break
        q = i
      }
      s = l[q]; sub(/^([ \t]|│)+/, "", s); sub(/([ \t]|│)+$/, "", s); print "Q " s
      for (i = q; i <= f; i++) { s = l[i]; gsub("❯", " ", s); print "S " s }
    }')" || return 1
  MENU_SHA="$(sed -n 's/^S //p' <<<"$out" | sha1sum)"; MENU_SHA="${MENU_SHA:0:12}"
  MENU_Q="$(sed -n 's/^Q //p' <<<"$out" | tr '\t' ' ')"
  return 0
}

# IS THE FOOTER COUNTING BACKGROUND WORK? Claude Code's status line names its
# running background shells: `⏵⏵ bypass permissions on · 1 shell · ← 1 agent`
# (read off this box's panes, 2026-10-22). "← 1 agent" is on every pane,
# working or not, so it is NOT read. Only the last two non-blank lines: a
# transcript further up that quotes "2 shells" is not a footer. Builtins only;
# it runs for every idle pane old enough to be stalled.
pane_footer_busy() {
  local -a L=()
  local i n seen=0
  mapfile -t L <<<"$1"
  n=${#L[@]}
  for (( i = n - 1; i >= 0 && seen < 2; i-- )); do
    [[ "${L[$i]}" =~ ^[[:space:]]*$ ]] && continue
    seen=$(( seen + 1 ))
    [[ "${L[$i]}" =~ (^|[·[:space:]])[0-9]+\ shells?([[:space:]·]|$) ]] && return 0
    [[ "${L[$i]}" == *"esc to interrupt"* ]] && return 0
  done
  return 1
}

# THE RUNNING DAEMON'S PID, wherever it was started from: the systemd unit's
# MainPID, else the pid file the no-systemd path writes (muxtopus, watchdog_up).
# Prints it and returns 0, or returns 1 when nothing is running.
#
# NEVER pgrep. Two accounts run two daemons from the same script path, and a
# pattern match would signal whichever one it found first -- the wrong
# account's, half the time.
daemon_pid() {
  local pid pidf
  if [ "${MUX_OS:-Linux}" = Darwin ]; then
    # launchd's own record of the job's process (`pid = N` while it runs).
    pid="$(launchctl print "$(mux_launchd_domain)/$(mux_launchd_label)" 2>/dev/null | awk '$1 == "pid" && $2 == "=" {print $3; exit}')"
    if [ "${pid:-0}" -gt 0 ] 2>/dev/null; then printf '%s' "$pid"; return 0; fi
  fi
  pid="$(systemctl --user show -p MainPID --value "$MUX_UNIT" 2>/dev/null)"
  if [ "${pid:-0}" -gt 0 ] 2>/dev/null; then printf '%s' "$pid"; return 0; fi
  pidf="$(mux_run_dir)/muxtopus-wd$MUX_SUFFIX.pid"
  if [ -f "$pidf" ]; then
    pid="$(cat "$pidf" 2>/dev/null)"
    # A pid in a stale file is whatever got that number next, so check it is
    # still a watchdog before handing it to a caller that will signal it.
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null \
       && ps -o args= -p "$pid" 2>/dev/null | grep -q 'claude-watchdog'; then
      printf '%s' "$pid"; return 0
    fi
  fi
  return 1
}

MODE="--once"; DRY=0
case "${1:---once}" in
  --once)    MODE=once ;;
  --dry-run) MODE=once; DRY=1 ;;
  --daemon)  MODE=daemon ;;
  --status)  [ -f "$ENABLED" ] && r=on || r=off
             [ -f "$MONITOR" ] && m=on || m=off
             hb="-"
             if [ -f "$STATE_DIR/heartbeat" ]; then
               hb="$(awk -F'\t' -v n="$(date +%s)" '{printf "%ds ago", n-$1}' "$STATE_DIR/heartbeat")"
             fi
             echo "# account=$MUX_LABEL restart=$r monitor=$m soft=$SOFT_PCT% hard=$HARD_PCT% interval=${INTERVAL}s usage-every=${USAGE_EVERY}m scanned=$hb"
             # A comment line, like the one above, so a reader that skips
             # `#` lines still gets exactly the rows the file holds.
             # WITH LANE HOSTS, A HOST COLUMN, appended like every column
             # before it: `local` for this machine's rows, then every lane
             # host's, from the copy of its status file this daemon brought
             # back (hosts_pass), with how old that copy is. Its panes are
             # THAT host's. Without any, the output is what it always was.
             if compgen -G "$STATE_DIR/hosts/*/status.tsv" >/dev/null; then
               echo "# $STATUS_COLS"$'\tHOST'
               [ -f "$STATUS" ] && awk -v OFS='\t' '{print $0, "local"}' "$STATUS"
               for _hf in "$STATE_DIR"/hosts/*/status.tsv; do
                 _h="$(basename "$(dirname "$_hf")")"
                 echo "# host=$_h status $(( $(date +%s) - $(stat -c %Y "$_hf") ))s old"
                 awk -v OFS='\t' -v h="$_h" '{print $0, h}' "$_hf"
               done
             else
               echo "# $STATUS_COLS"
               [ -f "$STATUS" ] && cat "$STATUS"
             fi
             exit 0 ;;
  # ARM AND DISARM ARE DECISIONS, and they are now RECORDED as such
  # (ARMED_ONCE). Whether this install has ever had one made is what tells a
  # box that was never armed -- the no-systemd start path used to skip it --
  # from one somebody disarmed on purpose. See the daemon's first-start block.
  --on)      : > "$ENABLED"; : > "$ARMED_ONCE"; echo "watchdog enabled"; exit 0 ;;
  --off)     rm -f "$ENABLED"; : > "$ARMED_ONCE"; echo "watchdog disabled"; exit 0 ;;
  --reload)  if pid="$(daemon_pid)"; then :
             else echo "watchdog ($MUX_LABEL) is not running" >&2; exit 1; fi
             kill -HUP "$pid" && echo "watchdog ($MUX_LABEL) reloading (pid $pid)"; exit $? ;;
  # GO NOW. The dashboard writes a schedule entry with `at:` already past and
  # then had nothing to do but wait for the next poll, so `c` took up to a
  # full INTERVAL (30s by default) to produce a window -- measured at 20-30s,
  # and felt like the dashboard had ignored the keypress. This cuts the sleep
  # short and the entry is launched within about a second.
  #
  # SIGCONT, NOT SIGUSR1, AND THE REASON IS A BUG AN EARLIER RELEASE SHIPPED
  # WITH. It sent SIGUSR1, whose DEFAULT ACTION IS TERMINATE -- so the first
  # `c` after an upgrade killed any daemon still running the older script,
  # which is every daemon not yet restarted. Measured on the author's own
  # box: the personal watchdog died on the first nudge and only came back
  # because systemd restarted it. On the machines this feature was written for
  # -- the ones with no systemd, where muxtopus nohups the daemon itself -- it
  # would have stayed dead until the next `muxtopus`.
  #
  # SIGCONT's default action is to continue a process that is already running,
  # which is to say NOTHING, and bash can still trap it. So an old daemon
  # ignores the nudge and keeps polling, exactly as it did before, and a new
  # one wakes. Verified both ways against a harness of the real loop.
  #
  # THE PID FILE IS THE SECOND HALF. daemon.pid is written only by a daemon
  # that has already installed the trap, so a matching pid proves the signal
  # will be caught rather than merely survived. It costs nothing and keeps the
  # nudge from reaching a process that is not ours at all.
  #
  # BEST EFFORT, ALWAYS. A nudge that cannot be delivered is not an error:
  # the entry is on disk and the next ordinary pass takes it, which is exactly
  # the old behaviour. So this never fails the thing that asked for it.
  --nudge)   if pid="$(daemon_pid)" \
                && [ "$(cat "$STATE_DIR/daemon.pid" 2>/dev/null)" = "$pid" ]; then
               kill -CONT "$pid" 2>/dev/null && exit 0
             fi
             exit 1 ;;
  # Lanes are named for their slug alone now; this takes the markers off the
  # windows an older release opened. The daemon does it once on its first
  # start, so this is for running it by hand, and --dry-run before that.
  # MODE, not work done here: the case runs long before the functions below
  # are defined, which is why --restore does the same. (Found by running it:
  # "migrate_window_names: command not found", exit 0, nothing migrated.)
  --migrate-names)
             MODE=migrate
             [ "${2:-}" = "--dry-run" ] && MIGRATE_DRY=dry ;;
  --monitor-on)  mkdir -p "$DIRECTIVES"; : > "$MONITOR"
                 echo "session monitoring enabled"; exit 0 ;;
  --monitor-off) rm -f "$MONITOR"; echo "session monitoring disabled"; exit 0 ;;
  --monitor-optout) [ -n "${2:-}" ] || { echo "need a session id" >&2; exit 2; }
             grep -qxF "$2" "$MON_OPTOUT" 2>/dev/null || printf '%s\n' "$2" >> "$MON_OPTOUT"
             echo "will not wind down $2"; exit 0 ;;
  --monitor-optin) [ -n "${2:-}" ] || { echo "need a session id" >&2; exit 2; }
             if [ -f "$MON_OPTOUT" ]; then grep -vxF "$2" "$MON_OPTOUT" > "$MON_OPTOUT.tmp" || true
                                           mv "$MON_OPTOUT.tmp" "$MON_OPTOUT"; fi
             echo "may wind down $2"; exit 0 ;;
  --monitor)     if [ -f "$MONITOR" ]; then echo on; else echo off; fi; exit 0 ;;
  --optout)  [ -n "${2:-}" ] || { echo "need a session id" >&2; exit 2; }
             grep -qxF "$2" "$OPTOUT" 2>/dev/null || printf '%s\n' "$2" >> "$OPTOUT"
             echo "watchdog will leave $2 alone"; exit 0 ;;
  --optin)   [ -n "${2:-}" ] || { echo "need a session id" >&2; exit 2; }
             if [ -f "$OPTOUT" ]; then grep -vxF "$2" "$OPTOUT" > "$OPTOUT.tmp" || true
                                       mv "$OPTOUT.tmp" "$OPTOUT"; fi
             echo "watchdog will resume $2"; exit 0 ;;
  --prompt)  # Is this pane (or a saved capture) at a prompt? The ONE detector:
             # muxtelegram.py asks here before a phone's answer is typed.
             #   sha <TAB> 12hex / yes <TAB> 0|1 / question <TAB> ... / the box
             [ -n "${2:-}" ] || { echo "need a pane id or a file" >&2; exit 2; }
             if [ -f "$2" ]; then _t="$(cat "$2")"
             else _t="$(mux_tmux capture-pane -p -t "$2" 2>/dev/null)" || { echo "no such pane: $2" >&2; exit 2; }; fi
             prompt_scan "$_t" || { echo "no prompt"; exit 1; }
             printf 'sha\t%s\nyes\t%s\nquestion\t%s\n%s\n' "$PROMPT_SHA" "$PROMPT_YES" "$PROMPT_Q" "$PROMPT_BOX"
             exit 0 ;;
  --tree)    MODE=tree ;;
  # THE REPORTS' VERDICTS, once, sending nothing (report_health).
  --health)  MODE=health ;;
  # THE BUDGET GUARD'S PICTURE, computed now (read-only: nothing is held,
  # launched or published by asking).
  --budget)  MODE=budget ;;
  # A MANUAL WEEKLY RESET the owner spent (the claude.ai reset button) and
  # usage.log could not see -- pressed and used up between two readings.
  # Counted as a whole week already consumed until the week's own reset.
  --budget-reset-spent)
             printf '%s\t%s\n' "$(date +%s)" "${2:-by hand}" >> "$STATE_DIR/week-resets"
             echo "recorded a manual weekly reset as spent ($MUX_LABEL); it counts until the week resets"
             exit 0 ;;
  --restore) MODE=restore; RESTORE_FILE="${2:-}" ;;
  --sync-inputs) MODE=sync-inputs; SYNC_ARG="${2:-}" ;;
  --check)   MODE=check; CHECK_ARG="${2:-}"; CHECK_BODY=""
             case "${2:-}" in --body) CHECK_ARG=""; CHECK_BODY=1 ;; esac
             case "${3:-}" in --body) CHECK_BODY=1 ;; esac ;;
  --install|--uninstall) MODE="${1#--}" ;;
  -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

UNIT_DIR="$HOME/.config/systemd/user"
UNIT="$UNIT_DIR/claude-watchdog$MUX_SUFFIX.service"
SELF="$(readlink -f "$0")"
SCRIPT_DIR="$(dirname "$SELF")"

# ON A MAC, a launchd agent in place of the unit (docs/mac-host.md). The same
# promises: started at load, started again when it exits (KeepAlive; launchd
# throttles a crash loop to one start in ten seconds, as RestartSec=10 does),
# the default account given no CLAUDE_CONFIG_DIR. PATH is written into it
# because launchd starts jobs with /usr/bin:/bin:/usr/sbin:/sbin, which has
# neither Homebrew's bash nor the GNU tools profile.sh would put first -- and
# bash itself is named, since the shebang's `env bash` would find 3.2.
if [ "${MUX_OS:-Linux}" = Darwin ] && { [ "$MODE" = install ] || [ "$MODE" = uninstall ]; }; then
  plist="$(mux_launchd_plist)"; dom="$(mux_launchd_domain)"; label="$(mux_launchd_label)"
  launchctl bootout "$dom/$label" >/dev/null 2>&1
  if [ "$MODE" = uninstall ]; then rm -f "$plist"; echo "removed $plist"; exit 0; fi
  mkdir -p "${plist%/*}" "$STATE_DIR"
  xml() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
  bash_bin="$(command -v bash)"; [ -x /opt/homebrew/bin/bash ] && bash_bin=/opt/homebrew/bin/bash
  {
    cat <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$bash_bin")</string>
    <string>$(xml "$SELF")</string>
PLISTEOF
    [ -n "$MUX_PROFILE" ] && printf '    <string>--profile</string>\n    <string>%s</string>\n' "$(xml "$MUX_PROFILE")"
    cat <<PLISTEOF
    <string>--daemon</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(xml "$PATH")</string>
PLISTEOF
    [ -n "$MUX_PROFILE" ] && printf '    <key>CLAUDE_CONFIG_DIR</key><string>%s</string>\n' "$(xml "$MUX_CONFIG_DIR")"
    cat <<PLISTEOF
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$(xml "$STATE_DIR/launchd.out")</string>
  <key>StandardErrorPath</key><string>$(xml "$STATE_DIR/launchd.out")</string>
</dict>
</plist>
PLISTEOF
  } > "$plist"
  launchctl bootstrap "$dom" "$plist" 2>/dev/null || launchctl load -w "$plist" 2>/dev/null
  : > "$ENABLED"
  sleep 1
  if daemon_pid >/dev/null; then
    echo "installed and running: $plist ($dom, account: $MUX_LABEL)"
    echo "armed -- press w on the dashboard to disarm"
    exit 0
  fi
  echo "installed but NOT running; check: launchctl print $dom/$label" >&2
  exit 1
fi

if [ "$MODE" = uninstall ]; then
  systemctl --user disable --now "claude-watchdog$MUX_SUFFIX.service" 2>/dev/null
  rm -f "$UNIT"; systemctl --user daemon-reload 2>/dev/null
  echo "removed $UNIT"; exit 0
fi

if [ "$MODE" = install ]; then
  # A USER service, and it only survives logout because apply-logind.sh turned
  # lingering on -- without that the manager stops with your last session and
  # takes this with it, which is the same failure it exists to work around.
  mkdir -p "$UNIT_DIR"
  # BOTH LINES ARE CONDITIONAL, and neither is cosmetic. --profile rejects an
  # empty name, so `--profile "" --daemon` would exit 2 and leave the default
  # account with a unit that restarts forever and never runs; and the default
  # account must be handed no CLAUDE_CONFIG_DIR at all, because setting it is
  # what sends a logged-in machine to the login screen (see profile.sh).
  cat > "$UNIT" <<UNITEOF
[Unit]
Description=Prompt Claude Code windows ($MUX_LABEL) to continue after a usage limit resets
After=default.target

[Service]
Type=simple
${MUX_PROFILE:+Environment=CLAUDE_CONFIG_DIR=$MUX_CONFIG_DIR}
ExecStart=$SELF ${MUX_PROFILE:+--profile "$MUX_PROFILE"} --daemon
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
UNITEOF
  systemctl --user daemon-reload
  systemctl --user enable --now "claude-watchdog$MUX_SUFFIX.service" >/dev/null 2>&1
  # RESTART, not just enable: a running daemon is a bash loop holding the copy
  # of this script it parsed at start, so `enable --now` on an already-active
  # unit would leave an edited watchdog unused. Same reason deck-status has R.
  systemctl --user restart "claude-watchdog$MUX_SUFFIX.service" >/dev/null 2>&1
  # Armed on install: watching without acting is not what anyone wants from
  # it. Turn it off any time with 'w' on the dashboard, or --off here.
  : > "$ENABLED"
  if systemctl --user is-active --quiet "claude-watchdog$MUX_SUFFIX.service"; then
    echo "installed and running: $UNIT  (account: $MUX_LABEL)"
    echo "armed -- press w on the dashboard to disarm"
  else
    echo "installed but NOT running; check: systemctl --user status claude-watchdog$MUX_SUFFIX" >&2
    exit 1
  fi
  if [ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" != "yes" ]; then
    echo "WARNING: lingering is off, so this dies at logout -- run apply-logind.sh" >&2
  fi
  exit 0
fi

log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

# Reset times are printed as a wall clock with no date ("resets 12:40pm"), so
# the day has to be inferred. Today's occurrence is right in the ordinary case
# (limit at 09:42, resets 12:40). A limit hit late at night names a time that
# already passed today, and there the answer is tomorrow -- 6h is comfortably
# past any real gap between hitting a limit and its reset, and comfortably
# short of the ~12h a late-night wrap would show.
reset_epoch() {
  local hhmm="$1" e now
  hhmm="$(sed -E 's/([ap]m)$/ \1/I' <<<"$hhmm")"     # 12:40pm -> 12:40 pm
  e="$(date -d "today $hhmm" +%s 2>/dev/null)" || return 1
  now="$(date +%s)"
  if [ -n "$e" ] && [ "$e" -lt $(( now - 21600 )) ]; then
    e="$(date -d "tomorrow $hhmm" +%s 2>/dev/null)"
  fi
  printf '%s' "$e"
}

# A date with no year ("Oct 10, 5pm", "Oct 10, 17:00") as an epoch: the
# weekly banner and usage.tsv both print one. More than eight days behind is
# next year's; nothing is ever further ahead than a week.
date_noyear() {
  local s e
  s="$(sed -E 's/,//; s/([0-9])([ap]m)$/\1 \2/I' <<<"$1")"
  e="$(date -d "$s" +%s 2>/dev/null)" || return 1
  [ -n "$e" ] && [ "$e" -lt $(( $(date +%s) - 8 * 86400 )) ] && e="$(date -d "$s next year" +%s 2>/dev/null)"
  printf '%s' "$e"
}

# THE LIMITS "hit your session limit" NEVER MATCHED. MEASURED across this
# box's transcripts -- the `<synthetic>` records Claude Code writes when it
# refuses a turn -- beside the session banners: 18 x "You've hit your weekly
# limit · resets Oct 10, 5pm (Europe/Bucharest)" and 7 x "You've reached your
# Fable limit. Run /usage-credits to continue or switch models". A window
# stopped by either was published as `idle`, and nothing restarted it. And on
# 2026-10-05 (roadmap 36) lanes ENDED THEIR TURN in their own words -- "your
# usage limit was reached", a subagent having hit it -- and were idle too.
# For a pane that is not working and shows no session banner:
#
#   week   the weekly banner; its reset carries a date
#   model  "reached your <Model> limit": no time on it -- usage.tsv's
#          model_reset when there is one
#   said   the last thing the session SAID is that it hit a limit. Taken only
#          when usage.log CORROBORATES it -- a reading at 100% (session or
#          week) within the hour around the stop -- because a model talking
#          ABOUT limits is not a model stopped by one, and this window types.
#
# A STOP IS DUE at its reset, OR EARLIER once a reading taken AFTER the stop
# shows the budget open again (session and week under 100%, the model too for
# a model stop): that is what a manual reset on claude.ai, or an early one,
# looks like from here. With no reset time at all the stop's own moment keys
# the PROMPTED ledger, so it is still prompted once.
#
# Sets LIM_KIND LIM_RESET LIM_EPOCH LIM_DUE; returns 1 when there is no limit.
LIM_SAID_RE='(usage|session|weekly|rate) limit (was |has been |is )?(reached|hit)|(hit|reached) (my|your|the|its|our) (session|weekly|usage) limit'
limit_scan() {
  local text="$1" said="$2" tat="$3" now="$4" r e at sp wp mp lo hi
  LIM_KIND=""; LIM_RESET="-"; LIM_EPOCH=""; LIM_DUE=0
  case "$tat" in ''|*[!0-9]*) tat="" ;; esac
  if grep -q "hit your weekly limit" <<<"$text"; then
    LIM_KIND=week
    r="$(grep -oE 'resets [A-Z][a-z]{2} [0-9]{1,2}, [0-9]{1,2}(:[0-9]{2})? ?[ap]m' <<<"$text" | tail -1)"
    r="${r#resets }"
    if [ -n "$r" ]; then LIM_RESET="${r// /}"; LIM_EPOCH="$(date_noyear "$r")"; fi
  elif grep -qE "reached your [A-Za-z0-9 .-]+ limit" <<<"$text"; then
    prompt_scan "$text" && return 1
    LIM_KIND=model
    r="$(usage_val model_reset)"
    [ -n "$r" ] && LIM_EPOCH="$(date_noyear "$r")"
  elif [ -n "$tat" ] && [ "$said" != "-" ] && grep -qiE "$LIM_SAID_RE" <<<"$said"; then
    prompt_scan "$text" && return 1
    lo="$(date -d "@$(( tat - 1800 ))" '+%F %T')"; hi="$(date -d "@$(( tat + 3600 ))" '+%F %T')"
    tail -n 400 "$USAGE_LOG" 2>/dev/null | awk -F'\t' -v lo="$lo" -v hi="$hi" '
      $1 >= lo && $1 <= hi && ($2 == "session=100%" || $4 == "week=100%") {f = 1}
      END {exit !f}' || return 1
    LIM_KIND=said
    wp="$(usage_val week_pct)"; wp="${wp%%.*}"
    if [ "${wp:-0}" -ge 100 ] 2>/dev/null; then
      r="$(usage_val week_reset)"; [ -n "$r" ] && LIM_EPOCH="$(date_noyear "$r")"
    else
      LIM_EPOCH="$(usage_val session_reset_at)"
    fi
  else
    return 1
  fi
  case "$LIM_EPOCH" in ''|*[!0-9]*) LIM_EPOCH="" ;; esac
  if [ -n "$LIM_EPOCH" ]; then
    [ "$LIM_RESET" = "-" ] && LIM_RESET="$(date -d "@$LIM_EPOCH" '+%b%d,%H:%M' 2>/dev/null || echo -)"
    [ "$now" -ge $(( LIM_EPOCH + GRACE )) ] && { LIM_DUE=1; return 0; }
  fi
  # Lifted early? A reading from AFTER the stop, with room in it again.
  at="$(usage_val at)"; sp="$(usage_val session_pct)"; wp="$(usage_val week_pct)"; mp="$(usage_val model_pct)"
  sp="${sp%%.*}"; wp="${wp%%.*}"; mp="${mp%%.*}"
  # No 5-hour limit: the session cannot be what still holds it.
  usage_no_session && sp=0
  if [ -n "$tat" ] && [ "${at:-0}" -gt "$tat" ] 2>/dev/null \
     && [ "${sp:-100}" -lt 100 ] 2>/dev/null && [ "${wp:-100}" -lt 100 ] 2>/dev/null \
     && { [ "$LIM_KIND" != model ] || [ "${mp:-100}" -lt 100 ] 2>/dev/null; }; then
    LIM_DUE=1
    # Keyed by the stop when it carries no reset, so it is prompted once.
    [ -n "$LIM_EPOCH" ] || LIM_EPOCH="$tat"
    return 0
  fi
  [ -n "$LIM_EPOCH" ] || LIM_EPOCH="$tat"
  return 0
}

transcript_of() {
  local sid="$1" f
  for f in "$MUX_CONFIG_DIR"/projects/*/"$sid".jsonl; do
    [ -f "$f" ] && { printf '%s' "$f"; return 0; }
  done
  return 1
}

# The tail is bounded because these files reach tens of MB; the last usage
# record is all we need and it is always near the end. A partial first line
# from the -c cut simply fails to match.
#
# The LAST record is not always the useful one: a usage-limit refusal is
# written as a synthetic message with every counter at zero, so a limited
# window would report a context of 0 -- exactly the window you most want to
# see the size of. Take the last NON-ZERO reading instead.
context_tokens() {
  local f="$1" v
  v="$(tail -c 400000 "$f" 2>/dev/null | grep '"usage"' | tail -20 \
       | mux_json -r '(.message.usage.cache_read_input_tokens // 0)
                + (.message.usage.cache_creation_input_tokens // 0)' 2>/dev/null \
       | grep -v '^0$' | tail -1)"
  printf '%s' "${v:-0}"
}

# Lifetime tokens for a session, scanned INCREMENTALLY: the byte offset and the
# running totals are cached, so only bytes appended since the last poll are
# read. The first sight of a session costs one full scan (~1-2s on a 15 MB
# transcript); every poll after it reads a few KB.
#
# Transcripts are append-only whole lines, so the previous size is a line
# boundary. A poll that lands mid-write starts mid-line, and that one record is
# skipped -- worth knowing, not worth a lock.
#
# SPENT is input + cache writes + output: the parts billed at or above full
# rate. Cache READS are counted separately because they are ~10% of the price,
# and lumping them in makes an efficient long session look ruinous.
token_totals() {
  local sid="$1" f="$2" cache="$TOKDIR/$sid"
  local off=0 spent=0 rd=0 size add_s add_r
  mkdir -p "$TOKDIR"
  [ -f "$cache" ] && read -r off spent rd < "$cache" 2>/dev/null
  off="${off:-0}"; spent="${spent:-0}"; rd="${rd:-0}"
  size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
  if [ "$size" -lt "$off" ]; then off=0; spent=0; rd=0; fi   # replaced/truncated
  if [ "$size" -gt "$off" ]; then
    read -r add_s add_r < <(
      tail -c +$(( off + 1 )) "$f" 2>/dev/null | grep '"usage"' \
        | mux_json -r '[ (.message.usage.input_tokens // 0)
                  + (.message.usage.cache_creation_input_tokens // 0)
                  + (.message.usage.output_tokens // 0),
                  (.message.usage.cache_read_input_tokens // 0) ] | @tsv' 2>/dev/null \
        | awk -F'\t' '{a+=$1; b+=$2} END{printf "%d %d", a+0, b+0}')
    spent=$(( spent + ${add_s:-0} )); rd=$(( rd + ${add_r:-0} ))
    printf '%s %s %s\n' "$size" "$spent" "$rd" > "$cache"
  fi
  printf '%s %s' "$spent" "$rd"
}

# WHEN THIS SESSION LAST TOOK A TURN, as an epoch -- and what it last said.
#
# NOT the transcript mtime, which this used to read and which is wrong by
# hours: Claude Code keeps appending bookkeeping records long after the work
# stops -- last-prompt, ai-title, mode, permission-mode, atis-latch,
# bridge-session -- and none of them carries a timestamp. MEASURED on a window
# that finished at 12:28 UTC: mtime said 20:06, so the dashboard called it idle
# for 31 seconds when it had been idle for four and a half hours, which is
# exactly backwards from what the column is for.
#
# So read the last record that IS a turn. The tail is bounded because these
# files reach tens of MB, and 200 lines is far more than the handful of
# trailing metadata records.
#
# AND, FROM THE SAME READ, THE LAST THING IT SAID: the last assistant text
# block in those 200 lines, folded to one line of at most 80 characters, for
# status.tsv's last column (SAID in --status, and a hidden-by-default column
# on the dashboard). It is here rather than in a function of its own because
# this read already runs for every session on every pass, and the text is in
# the same lines: ONE mux_json process per session per pass, as before, never
# two. The filter emits one @tsv row per turn -- its timestamp, then any text
# blocks an assistant turn carries -- and awk keeps the last of each.
#
# THE FILTER'S ODD CORNERS ARE ALL MEASURED, across the three tiers mux_json
# can be (the real jq, jq.py, muxjson.py -- tests/test_muxjson.py runs this
# exact string through each against tests/fixtures/said/):
#   * `.message.content | .[]?`, not `.message.content[]`. muxjson refuses
#     the postfix form, and without the `?` an assistant record whose content
#     is a string made the tiers disagree: jq dropped that record, muxjson
#     skipped it, and jq.py raised -- which ended the whole read and blanked
#     the idle column along with the digest. (11713 assistant records in
#     this box's 40 newest transcripts: every one an array of objects. The
#     guard is for the record nobody has seen yet.)
#   * `select(.type=="assistant")` INSIDE the array, so a user turn -- whose
#     content IS often a string -- contributes its timestamp and nothing else.
#   * `.timestamp // ""` rather than `// empty`: every turn is a row, and a
#     turn with no timestamp is skipped by awk exactly as `// empty` skipped
#     it before. The epoch is byte-for-byte what it was.
#
# FOLDED IN AWK, BECAUSE IT IS THE LAST COLUMN: a tab in it would add a
# column and a newline would add a row. @tsv has already written a tab,
# newline and carriage return as the two characters \t \n \r and a backslash
# as \\, so awk splits on the \\ pairs first (a literal backslash-n in the
# text is a backslash and an n, not a newline), turns the escapes and any
# other control character into a space, and squeezes the runs. awk replaces
# the `tail -1` that was here: the process count is unchanged.
#
# HONEST WHEN IT HAS NOTHING: TURN_SAID stays `-` when there is no text
# block in the window (or no transcript at all -- the caller's default),
# never an empty field that would read as "said nothing". A session whose
# last record is a tool call shows its last TEXT, which is older; the IDLE
# column beside it already says how old the turn is.
TURN_FILTER='select(.type=="assistant" or .type=="user") | [.timestamp // "", (select(.type=="assistant") | .message.content | .[]? | select(.type? == "text") | .text // empty)] | @tsv'
last_turn() {
  local f="$1" out ts said
  TURN_AT=""; TURN_SAID="-"
  out="$(tail -n 200 "$f" 2>/dev/null |
         mux_json -r "$TURN_FILTER" 2>/dev/null |
         awk -F'\t' '
           function fold(s,   n, p, i, o) {
             n = split(s, p, /\\\\/)
             for (i = 1; i <= n; i++) {
               gsub(/\\[tnr]/, " ", p[i])
               o = o (i > 1 ? "\\" : "") p[i]
             }
             gsub(/[\001-\037\177]/, " ", o)
             gsub(/  +/, " ", o); sub(/^ /, "", o); sub(/ $/, "", o)
             return o
           }
           { if ($1 != "") ts = $1
             for (i = NF; i >= 2; i--) { t = fold($i); if (t != "") { said = t; break } } }
           END { printf "%s\t%s", ts, said }')"
  ts="${out%%$'\t'*}"; said="${out#*$'\t'}"
  [ -n "$said" ] && said_cut "$said"
  [ -n "$ts" ] || return 1
  TURN_AT="$(date -d "$ts" +%s 2>/dev/null)"
}

# EIGHTY CHARACTERS, NOT EIGHTY BYTES. The text is often not ASCII -- an em
# dash, a tick, anything in another script -- and a cut through the middle
# of a UTF-8 sequence is a column the dashboard decodes as garbage. `cut -c`
# is no help: MEASURED on this box's coreutils under en_US.UTF-8, `cut -c1-2`
# of "héllo" is "h" and half of the é. Bash's own ${s:0:80} counts
# characters in a UTF-8 locale and bytes in C, and a daemon started on a
# fresh box can easily have no LANG at all -- so the locale is set here, for
# this function only (a `local LC_ALL` is put back on return, measured), to
# the first UTF-8 one the machine has. Probed once, on first use.
#
# With none at all (a libc with no UTF-8 locale installed), the cut is in
# bytes and said_whole takes back a character it split: shorter, never
# broken.
SAID_LOCALE="?"
said_cut() {
  local s="$1" probe='é' l
  if [ "$SAID_LOCALE" = "?" ]; then
    SAID_LOCALE=""
    for l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
      if ( LC_ALL="$l"; p='é'; [ "${#p}" = 1 ] ) 2>/dev/null; then
        SAID_LOCALE="$l"; break
      fi
    done
  fi
  [ -n "$SAID_LOCALE" ] && local LC_ALL="$SAID_LOCALE"
  s="${s:0:80}"
  [ "${#probe}" = 1 ] || s="$(said_whole "$s")"
  s="${s% }"
  TURN_SAID="${s:--}"
}

# A cut made in BYTES, with a character it split taken off the end. Walks
# back over at most three continuation bytes to the lead byte and drops the
# lot if the lead byte promised more than is there. Only reached on a
# machine with no UTF-8 locale at all.
said_whole() {
  local s="$1" LC_ALL=C k=1 b need
  while [ "$k" -le 4 ] && [ "$k" -le "${#s}" ]; do
    printf -v b '%d' "'${s:${#s}-k:1}"
    [ "$b" -lt 0 ] && b=$(( b + 256 ))
    if [ "$b" -lt 128 ]; then
      break                                         # ASCII: nothing split
    elif [ "$b" -ge 192 ]; then                     # the lead byte
      if [ "$b" -ge 240 ]; then need=4; elif [ "$b" -ge 224 ]; then need=3; else need=2; fi
      [ "$need" -gt "$k" ] && s="${s:0:${#s}-k}"
      break
    fi
    k=$(( k + 1 ))
  done
  printf '%s' "$s"
}

# One field out of the usage cache. Cheap -- eight lines, and the watchdog
# already keeps it warm on its own hourly clock.
usage_val() {
  awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "$USAGE" 2>/dev/null
}

# THE CONTROLLER'S READING, for a host on the same account. hosts_pass pushes
# the controller's usage.tsv here as usage-controller.tsv (hosts.conf `usage =
# controller` in that host's section). When THIS host's own probe has failed
# ("no usage panel appeared") its usage.tsv ages out, and a host that kept
# believing a six-day-old week=100% held every launch. usage_pick makes
# usage_val read the pushed file when it is fresher than the own one; the own
# file stays the only one the probe writes.
USAGE_OWN="$USAGE"
usage_pick() {
  local own pushed="$STATE_DIR/usage-controller.tsv" a b
  USAGE="$USAGE_OWN"
  [ -f "$pushed" ] || return 0
  a="$(awk -F'\t' '$1=="at"{print $2; exit}' "$USAGE_OWN" 2>/dev/null)"
  b="$(awk -F'\t' '$1=="at"{print $2; exit}' "$pushed" 2>/dev/null)"
  case "$b" in ''|*[!0-9]*) return 0 ;; esac
  case "$a" in ''|*[!0-9]*) a=0 ;; esac
  [ "$b" -gt "$a" ] && USAGE="$pushed"
  return 0
}

# DOES THIS ACCOUNT HAVE A 5-HOUR LIMIT AT ALL? claude-usage.sh writes
# `session_limit none` when /usage shows the week block and no session block
# -- a normal, lasting state for some accounts, judged afresh on every read.
# Then session_pct and session_reset_at are EMPTY, and every reader that would
# have called an empty reading "blind" or "unknown" (and held, waited or said
# STALLED on it) asks this first: there is no session budget to guard, and
# the week governs alone. Anything else, including a cache older than the
# field, is an account with the limit, read exactly as before.
usage_no_session() {
  [ "$(usage_val session_limit)" = none ]
}

# Which band a session is in: 0 none, 1 soft, 2 hard.
#
# The WEEK escalates rather than setting the band by itself, because the two
# budgets mean different things: the session bucket refills in five hours, the
# weekly one will not refill tonight. So a nearly-spent week turns a soft band
# hard and gives an otherwise-quiet session a nudge -- but it never winds down
# a session that has barely started, which would spend a checkpoint turn to
# save a bucket that is about to refill anyway.
#
# A THIRD ARGUMENT SHIFTS BOTH SESSION LINES: the budget guard's priority
# class (budget_prio_shift), so a p2 lane is nudged and wound down ten points
# before a p1 and a release lane ten points after. The week is not shifted:
# it is one bucket for every class, and the guard paces it on launches.
band_for() {
  local s="${1%%.*}" w="${2%%.*}" sh="${3:-0}" b=0 soft hard
  case "$s" in ''|*[!0-9]*) s=0 ;; esac
  case "$w" in ''|*[!0-9]*) w=0 ;; esac
  soft=$(( SOFT_PCT + sh )); hard=$(( HARD_PCT + sh ))
  [ "$hard" -gt 99 ] && hard=99
  [ "$s" -ge "$soft" ] && b=1
  [ "$s" -ge "$hard" ] && b=2
  if [ "$w" -ge "$HARD_PCT" ]; then
    [ "$b" -eq 1 ] && b=2
    [ "$b" -eq 0 ] && b=1
  fi
  printf '%s' "$b"
}

# The last time this session was wound down, as an epoch.
last_wound() {
  awk -F'\t' -v s="$1" '$1==s{v=$4} END{print (v?v:"-")}' "$WOUND" 2>/dev/null || echo -
}

# The QUANTIZED RESET EPOCH of this session's most recent HARD wind-down, or
# "" when it was never wound down hard. Band 1 is a note about style and the
# window keeps working through it; band 2 is the one that says "then stop", so
# band 2 is the only one that owes the window a way back. The epoch is the key
# wind_down already wrote -- session_reset_at rounded to a quarter hour -- so
# the resume needs no second idea of when the budget comes back.
last_hard_wound() {
  awk -F'\t' -v s="$1" '$1==s && $2==2{v=$3} END{print v}' "$WOUND" 2>/dev/null
}

# HAS THIS SESSION ALREADY BEEN PROMPTED FOR THIS LIMIT WINDOW? The two paths
# key the same window differently -- the due path by the epoch parsed out of
# the banner, this one by session_reset_at rounded to a quarter hour -- so they
# are compared with a quarter hour of tolerance rather than for equality. Two
# real limit windows are five hours apart, so nothing can be confused with its
# neighbour, and the two paths cannot both fire for one reset.
prompted_near() {
  awk -F'\t' -v s="$1" -v e="$2" \
    '$1==s && ($2-e <= 900 && e-$2 <= 900){f=1} END{exit !f}' \
    "$PROMPTED" 2>/dev/null
}

# AN OPEN HANDOVER IS THE SIGNAL THAT A WOUND-DOWN WINDOW MEANT TO CONTINUE.
# The band-2 directive tells the worker to write one and then stop, so the
# file being there and NOT in done/ is the window saying "there is more"; a
# handover in done/ is `handover.sh done` having been run, which is the lane
# saying it is finished, and a finished lane must never be poked. The slug is
# derived with lane_slug_of, the same function the directive built the path it
# asked for with -- one function, so the file we look for is the file the
# worker was told to write.
wound_lane_open() {
  local lane; lane="$(lane_slug_of "$1")"
  [ -n "$lane" ] && [ "$lane" != "-" ] || return 1
  [ -f "$HANDOVERS/STATUS-$lane.md" ] || return 1
  [ ! -f "$HANDOVERS/done/STATUS-$lane.md" ]
}

# THE WORK-IN-PROGRESS COMMIT (WATCHDOG_WIP_COMMIT, default on). A lane told
# to checkpoint is told to "commit it" -- and whether it does depends on how
# much of the window is left to do it with. MEASURED on a wave of local-model
# lanes: the ones that hit the limit mid-edit left a dirty worktree and a
# handover that described files nobody could `git log`. So the watchdog
# commits what is there BEFORE it asks: the request then lands on a tree that
# is already safe, and a lane that never gets to answer has lost nothing.
#
# It commits and does nothing else, and only where a commit cannot hurt:
#  - in the worktree the window's folder is in, on the branch checked out
#    there -- never a detached HEAD (the commit would belong to no branch),
#    never the default branch (origin's HEAD, init.defaultBranch, main,
#    master: `main` only fast-forwards, and a wip commit on it is a push
#    waiting to go wrong), and only for a window that IS a lane (it has an
#    open handover) -- an orchestrator's or a person's window is not ours;
#  - never in the middle of a merge, rebase, cherry-pick, revert or bisect:
#    `git commit` there would CONCLUDE the operation with whatever is staged;
#  - never when the index is locked (the lane's own git is running);
#  - never on a release/* branch: what is on it is what ships, and a wip
#    commit there is one tag away from a release;
#  - never when an UNTRACKED file that is not ignored looks like a secret
#    (wip_secret_pattern): `git add -A` stages everything, and a fresh
#    worktree is routinely handed a .env and a certs/ folder that nobody
#    meant to commit. The whole commit is refused -- nothing is staged, not
#    even the harmless files, because a half-added tree is a state the lane
#    did not make -- and the reason names the PATTERN and how many files,
#    never a file's content. An ignored .env is git's to skip and is no
#    obstacle; a tracked one is the repository's own decision;
#  - never a push, an amend or a branch switch;
#  - nothing changed: nothing committed, nothing logged above a debug line.
# Hooks run -- a repository that scans commits for secrets keeps that scan --
# under a time limit, because a hook that runs a test suite must not hold the
# whole pass. A box with no git identity (a fresh machine, and every machine
# that commits per-repo with -c) would fail the commit, so one is supplied for
# this commit alone, saying who made it. WIP_WHY says what happened.
WIP_COMMIT="${WATCHDOG_WIP_COMMIT:-on}"
WIP_WHY=""
wip_default_branch() {   # the branch names a wip commit never lands on, one per line
  local r
  r="$(git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null)" && printf '%s\n' "${r#origin/}"
  git -C "$1" config --get init.defaultBranch 2>/dev/null
  printf 'main\nmaster\n'
}
# The pattern an untracked path trips, or nothing. Case is ignored; *token*
# is asked of the whole path (a tokens/ folder), the rest of the file's name,
# certs of any folder on the way to it. Wide on purpose: a refusal costs one
# log line and the lane's own commit, a wrong yes publishes a key.
wip_secret_pattern() {
  local p="${1,,}" b
  b="${p##*/}"
  case "$b" in
    .env*) printf '.env*'; return 0 ;;
    *.key) printf '*.key'; return 0 ;;
    *.pem) printf '*.pem'; return 0 ;;
    *npmrc*) printf '*npmrc*'; return 0 ;;
    id_*) printf 'id_*'; return 0 ;;
  esac
  case "/$p" in */certs/*) printf 'certs/'; return 0 ;; esac
  case "$p" in *token*) printf '*token*'; return 0 ;; esac
  return 1
}
wip_commit() {   # wip_commit SLUG CWD -- 0 when it committed
  local slug="$1" cwd="$2" top gd br m out defs id=() row pat pats="" nsec=0
  WIP_WHY=""
  [ "$WIP_COMMIT" = on ] || { WIP_WHY="WATCHDOG_WIP_COMMIT=$WIP_COMMIT"; return 1; }
  [ "$DRY" != 1 ] || { WIP_WHY="a dry run"; return 1; }
  [ -n "$slug" ] && [ "$slug" != - ] && [ -f "$HANDOVERS/STATUS-$slug.md" ] || { WIP_WHY="not a lane with an open handover"; return 1; }
  command -v git >/dev/null 2>&1 || { WIP_WHY="no git here"; return 1; }
  [ -n "$cwd" ] && [ -d "$cwd" ] || { WIP_WHY="its folder is unknown"; return 1; }
  top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$top" ] || { WIP_WHY="$cwd is not in a git worktree"; return 1; }
  gd="$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null)" || { WIP_WHY="no git dir for $top"; return 1; }
  br="$(git -C "$top" symbolic-ref -q --short HEAD 2>/dev/null)" || { WIP_WHY="detached HEAD in $top"; return 1; }
  # Read into a variable, THEN matched. Piped straight into `grep -q` this
  # check failed OPEN: grep exits at the first match, the function writing
  # the list dies of SIGPIPE, and under pipefail the pipeline is then false
  # -- "not a default branch" -- exactly when it matched. MEASURED in this
  # check's own test, which committed on main.
  defs="$(wip_default_branch "$top")"
  if grep -qxF -- "$br" <<<"$defs"; then WIP_WHY="$top is on $br, a default branch"; return 1; fi
  case "$br" in release/*) WIP_WHY="$top is on $br, a release branch"; return 1 ;; esac
  for m in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-merge rebase-apply; do
    [ -e "$gd/$m" ] && { WIP_WHY="$top is in the middle of a ${m%_HEAD} (${m})"; return 1; }
  done
  [ -e "$gd/index.lock" ] && { WIP_WHY="$top's index is locked (git is running there)"; return 1; }
  [ -n "$(git -C "$top" status --porcelain 2>/dev/null | head -1)" ] || { WIP_WHY="nothing changed in $top"; return 1; }
  # THE UNTRACKED, NOT-IGNORED FILES, every one of them (-uall: a new folder
  # is otherwise one row, "certs/", and a key inside newdir/ would not be
  # seen at all), NUL-separated so a name with a blank or a quote is read as
  # it is. Only the "??" rows: a modified tracked file is already the
  # repository's. A status that fails is "cannot tell", which is a no.
  while IFS= read -r -d '' row; do
    case "$row" in '?? '*) ;; *) continue ;; esac
    if pat="$(wip_secret_pattern "${row#'?? '}")"; then
      nsec=$(( nsec + 1 ))
      case " $pats " in *" $pat "*) ;; *) pats="${pats:+$pats }$pat" ;; esac
    fi
  done < <(git -C "$top" status --porcelain --untracked-files=all -z 2>/dev/null || printf '?? .env.status-failed\0')
  if [ "$nsec" -gt 0 ]; then
    WIP_WHY="$nsec untracked file(s) in $top that are not ignored look secret (pattern: $pats); nothing was staged -- ignore them or commit by hand"
    return 1
  fi
  [ -n "$(git -C "$top" config user.email 2>/dev/null)" ] || id=(-c user.name="muxtopus watchdog" -c user.email="muxtopus-watchdog@localhost")
  if ! out="$(timeout 60 git -C "$top" add -A 2>&1)"; then WIP_WHY="git add failed in $top: ${out:0:200}"; return 1; fi
  if ! out="$(timeout 120 git -C "$top" "${id[@]}" commit -q -m "wip: $slug checkpoint" 2>&1)"; then
    WIP_WHY="git commit failed in $top (a hook? nothing was pushed, the changes stay staged): ${out:0:200}"; return 1
  fi
  WIP_WHY="committed $(git -C "$top" rev-parse --short HEAD 2>/dev/null) on $br in $top"
  return 0
}
# One log line per attempt worth reading; "nothing changed" and "not a lane"
# are every idle window on every wind-down, and say nothing.
wip_commit_logged() {   # wip_commit_logged SLUG CWD WHEN
  if wip_commit "$1" "$2"; then log "wip commit for $1 ($3): $WIP_WHY -- not pushed (WATCHDOG_WIP_COMMIT)"
  else case "$WIP_WHY" in WATCHDOG_WIP_COMMIT=*|"a dry run"|"not a lane"*|"nothing changed"*) ;;
         *) log "no wip commit for $1 ($3): $WIP_WHY" ;; esac
  fi
}

# Hand a WORKING session one line about its budget, at most once per band per
# limit window. The session is never told why -- it reads as an instruction,
# not as a negotiation -- and this ledger is the only place the reason is
# recorded, which is the whole point of deciding out here.
wind_down() {
  local sid="$1" name="$2" ctx="$3" st="$4" oo="$5" spct="$6" wpct="$7" key="$8" now="$9" wcwd="${10-}"
  [ -f "$MONITOR" ] || return 0
  # A dry run reports; it never speaks to a session.
  [ "$DRY" = 1 ] && return 0
  grep -qxF "$sid" "$MON_OPTOUT" 2>/dev/null && return 0
  # Only a session that is DOING something can be wound down. An idle one has
  # already stopped, and typing at it would start work rather than end it.
  [ "$st" = "working" ] || return 0

  # THE BUDGET GUARD'S CLASS of this window shifts its lines (band_for),
  # and only while the guard is on: off is exactly the behaviour before it.
  local prio=p1 sh=0
  if [ "$BUDGET" = on ]; then
    prio="$(budget_prio_of_slug "$(lane_slug_of "$name")")"
    sh="$(budget_prio_shift "$prio")"
  fi
  local b; b="$(band_for "$spct" "$wpct" "$sh")"
  [ "$b" = 0 ] && return 0

  # THE HARD BAND ONLY FIRES WHEN IT BUYS SOMETHING. A wind-down costs a
  # checkpoint turn, and that is only worth paying when the resume will be a
  # FRESH window -- a big context being the whole reason to restart rather than
  # continue -- or when /low-priority is not available to carry this session
  # through the limit. Otherwise the cheapest correct thing is to let it reach
  # the banner and continue from there, which costs nothing at all.
  #
  # EXCEPT FOR A LOWER CLASS UNDER THE GUARD. Pausing a p2 or ops lane early
  # is not about that lane's own restart: it is what leaves the rest of the
  # window to the p1 and release lanes, so it is worth the checkpoint turn
  # whatever this lane's context.
  if [ "$b" = 2 ] && [ "$prio" != p2 ] && [ "$prio" != ops ]; then
    local wi="${wpct%%.*}"
    case "$wi" in ''|*[!0-9]*) wi=0 ;; esac
    if [ "${ctx:-0}" -le "$FRESH_CTX" ] && [ "$wi" -lt "$LOWPRI_WEEK" ]; then
      return 0
    fi
  fi

  # QUANTIZE THE WINDOW KEY. session_reset_at is re-derived from a wall clock
  # the panel rounds, and it drifts a minute between scrapes -- usage.log shows
  # "resets 10:39" four times then "10:40". An unrounded key makes that jitter
  # look like a NEW limit window, so the same band fires again: MEASURED, one
  # session took the soft nudge twice on keys 60 seconds apart. Rounding to a
  # quarter hour is stable against that and cannot merge two real windows,
  # which are five hours apart.
  local qkey=$(( ( ${key:-0} + 450 ) / 900 * 900 ))
  if awk -F'\t' -v s="$sid" -v b="$b" -v k="$qkey" \
       '$1==s && $2==b && $3==k{f=1} END{exit !f}' "$WOUND" 2>/dev/null; then
    return 0
  fi

  local msg reset
  reset="$(usage_val session_reset)"
  if [ "$b" = 2 ]; then
    # What is on disk is committed first (wip_commit): the request below then
    # lands on a tree that is already safe.
    wip_commit_logged "$(lane_slug_of "$name")" "$wcwd" "budget checkpoint"
    msg="Budget checkpoint: land the step you are on now and commit it, then write a handoff to $HANDOVERS/STATUS-$(lane_slug_of "$name").md saying what is done, what is next and anything half-finished. Then stop. The budget resets at ${reset:-the top of the hour}; do not start what you cannot finish before then."
  else
    msg="Budget note: this window is past the halfway mark. Stop spawning subagents unless a task genuinely needs one, and prefer targeted greps and partial reads over whole files."
  fi

  mkdir -p "$DIRECTIVES"
  printf '%s\n' "$msg" > "$DIRECTIVES/$sid"
  printf '%s\t%s\t%s\t%s\n' "$sid" "$b" "$qkey" "$now" >> "$WOUND"
  log "wound down ${sid:0:8} in $name band=$b session=${spct}% week=${wpct}% ctx=$ctx$([ "$sh" != 0 ] && printf ' class=%s' "$prio")"
  wound="$now"
}

# ------------------------------------------------------------- schedules
# One header field. Values may contain colons (a Windows path, a time), so
# take everything after the first "key: " rather than splitting on the colon.
sched_field() {
  awk -v k="$2" '/^---$/{exit} index($0, k": ")==1{print substr($0, length(k)+3); exit}' "$1"
}

# Everything after the first --- line: the prompt body.
sched_body() {
  awk 'p{print} /^---$/{p=1}' "$1"
}

# A BRIEF TOO SHORT TO BE ONE: not started. A schedule whose body was lost
# (an editing step that failed between writing the header and the task, a
# heredoc that came out empty) used to launch a window with nothing to do but
# its identity, and that window then guessed its work. With
# MUXTOPUS_SCHED_MIN_BRIEF set, a work entry whose body has fewer non-blank
# characters than that waits, with the reason in --check, and starts on the
# first pass after the task is written. Resume entries are exempt: their
# prompt is composed by this scheduler. Off (0) by default.
sched_brief_short() {
  local f="$1" min="${MUXTOPUS_SCHED_MIN_BRIEF:-0}" n
  [ "$min" -gt 0 ] 2>/dev/null || return 1
  [ -n "$(sched_field "$f" resume)" ] && return 1
  n=$(sched_body "$f" | tr -d '[:space:]' | wc -c)
  [ "$n" -lt "$min" ] || return 1
  BRIEF_WHY="its brief is $n characters, under MUXTOPUS_SCHED_MIN_BRIEF=$min: not started until the task is written"
  return 0
}

# THE LANE SLUG OF A LIVE WINDOW: its tmux name with any depth markers off.
#
# A lane's window is now named for its slug alone (tree_wname), so for a window
# this release opened this returns the name unchanged. IT STILL STRIPS, and
# must keep stripping for a good while yet: windows opened by an older release
# are still on screen, and windows.tsv snapshots taken by one are still on
# disk. The slug -- never the display name -- is what every handover path is
# built from, and a wind-down that asked for STATUS-➥27-storage.md while the
# same window's footer told the worker STATUS-27-storage.md would be two files
# for one lane with nothing watching the one that was written.
lane_slug_of() {
  local n="${1//➥/}"
  printf '%s' "$n"
}

# THE SLUG IS THE LANE'S NAME, and it is the same string in four places: the
# tmux window, the handover file, the `handover.sh done <slug>` the worker is
# told to run at the end, and the tree below. One string, or those four
# disagree.
#
# MEASURED, first run of the day: `title: 27-storage wave 2` derived the slug
# 27-storage-wave-2, while the lane's own brief told the same worker to use
# `handover.sh path 27-storage`. Two handover files for one lane, nothing
# watching the one that was written, and no warning anywhere. So:
#
#   * an explicit `slug:` field WINS over the title, which is how you pin a
#     lane's name when its title reads like a sentence;
#   * a derived slug that is not its source character for character is
#     REPORTED (sched_slug_warn) rather than adopted in silence;
#   * and the resolved slug is rendered INTO the pasted body, so the worker
#     reads the same answer the tooling computed instead of guessing.
sched_sanitise() {
  local s
  s="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-')"
  printf '%s' "${s:0:MAX_SLUG}"
}

sched_slug() {
  local f="$1" s
  s="$(sched_field "$f" slug)"
  [ -n "$s" ] || s="$(sched_field "$f" title)"
  [ -n "$s" ] || s="$(basename "$f" .md)"
  sched_sanitise "$s"
}

# Empty when the slug is exactly what was written down; otherwise the sentence
# that says why it is not. Not fatal -- a name that sanitises is still a name --
# but it is the difference between a lane the tooling can follow and two files
# nobody reconciles, so it is said out loud in the log, in --check and in the
# dashboard rather than left to be rediscovered.
sched_slug_warn() {
  local f="$1" raw src slug
  raw="$(sched_field "$f" slug)"; src="slug"
  if [ -z "$raw" ]; then raw="$(sched_field "$f" title)"; src="title"; fi
  [ -n "$raw" ] || return 0
  slug="$(sched_sanitise "$raw")"
  [ "$slug" = "$raw" ] && return 0
  if [ "${#raw}" -gt "$MAX_SLUG" ] && [ "${raw:0:MAX_SLUG}" = "$slug" ]; then
    printf 'the %s is %s characters, so the slug is TRUNCATED to "%s" -- set slug: to pin it' \
      "$src" "${#raw}" "$slug"
  else
    printf 'the %s "%s" is not a slug; it becomes "%s" -- set slug: to pin it' \
      "$src" "$raw" "$slug"
  fi
}

# How old the usage cache is, in minutes. -1 when there is no readable stamp,
# which is a different answer from "old" and is treated as one.
usage_age_min() {
  local at now
  at="$(usage_val at)"
  case "$at" in ''|*[!0-9]*) printf -- '-1'; return 0 ;; esac
  now="$(date +%s)"
  printf '%s' $(( (now - at) / 60 ))
}

# Is this item due, and WHY.
#
#   0  due       -- SCHED_WHY_TXT says which gate fired
#   1  waiting   -- SCHED_WHY_TXT says what it is waiting for
#   2  stalled   -- it cannot be evaluated at all, and that is now SAID
#
# `at: reset` HAS TWO GATES, and they mean materially different things. The
# README used to describe them as one sentence, which cost a round of guessing
# about why a window opened:
#
#   1. THE BUDGET READS FRESH (session_pct <= 10). A rolling window that has
#      just rolled has no reset time at all -- the documented trap -- so a
#      barely-touched budget is due on its own account. It fires when the
#      account is idle, whether or not anything ever hit a limit.
#   2. THE WINDOW ROLLED OVER (now >= session_reset_at + GRACE). It fires when
#      the five hours are up, whatever the budget then reads.
#
# Both of today's launches went through this and each took a DIFFERENT gate --
# the first the reset epoch (10:10 had passed), the second the fresh budget
# (4%). Which one fired is now in the log line, so a launch is explicable
# afterwards instead of being reconstructed.
#
# AND A MISSING READING IS NOT A "NO". sched_due used to coerce an empty
# session_pct to 100, which fails gate 1, while an empty session_reset_at
# fails gate 2 -- so an unreadable usage.tsv made every `at: reset` entry
# PERMANENTLY undue, with no log line and no error. That is the worst failure a
# scheduler can have and it is what verdict 2 exists to end.
SCHED_WHY_TXT=""
# Set alongside verdict 2 when a fresh /usage reading is what would unblock it.
SCHED_WANT_PROBE=0
sched_due() {
  local at="$1" now="$2" e sp age hhmm
  SCHED_WHY_TXT=""; SCHED_WANT_PROBE=0
  if [ "$at" = reset ]; then
    # NO 5-HOUR LIMIT, NO 5-HOUR WINDOW TO WAIT FOR. Both gates are about a
    # session budget this account does not have: gate 1 would read an empty
    # session_pct as blind and gate 2 has no session_reset_at, which is
    # exactly the STALLED case below -- an entry nothing could ever make due.
    # The budget is as fresh as it will ever be, so it is due now; a spent
    # week still holds it at budget_gate, as it holds every other start.
    if usage_no_session; then
      SCHED_WHY_TXT="due: this account has no 5-hour limit, so there is no session reset to wait for (read $(usage_age_min)m ago)"
      return 0
    fi
    sp="$(usage_val session_pct)"; sp="${sp%%.*}"
    e="$(usage_val session_reset_at)"
    age="$(usage_age_min)"
    case "$sp" in ''|*[!0-9]*) sp="" ;; esac
    case "$e" in ''|*[!0-9]*) e="" ;; esac
    hhmm="-"; [ -n "$e" ] && hhmm="$(date -d "@$e" '+%H:%M' 2>/dev/null)"

    # CAN GATE 1 SEE ANYTHING AT ALL? A blind gate is not a closed one, and
    # the difference is the whole of observation 3: an absent reading used to
    # be coerced into "not due" and was then indistinguishable from a budget
    # that is genuinely still full.
    local blind=""
    if [ -z "$sp" ]; then
      blind="$USAGE carries no session_pct"
    elif [ "$age" -lt 0 ]; then
      blind="$USAGE carries no readable timestamp, so its ${sp}% cannot be trusted"
    elif [ "$age" -gt "$USAGE_STALE" ]; then
      blind="the ${sp}% reading is ${age}m old, past the ${USAGE_STALE}m limit"
    fi

    if [ -z "$blind" ] && [ "$sp" -le 10 ]; then
      SCHED_WHY_TXT="due: the budget reads fresh (${sp}%, read ${age}m ago)"
      return 0
    fi
    if [ -n "$e" ] && [ "$now" -ge $(( e + GRACE )) ]; then
      SCHED_WHY_TXT="due: the session window rolled over at $hhmm"
      return 0
    fi

    # Neither gate fired. A blind gate 1 is worth a probe whatever happens
    # next: it is the only thing that can make this entry due before the reset.
    [ -n "$blind" ] && SCHED_WANT_PROBE=1

    # STALLED IS RESERVED FOR "no future moment can make this due". With a
    # reset epoch ahead the entry has a definite appointment, so a stale
    # budget only costs it the earlier of two gates -- worth saying, not worth
    # calling a stall.
    if [ -n "$blind" ] && [ -z "$e" ]; then
      SCHED_WHY_TXT="STALLED: neither gate can fire -- $blind, and there is no session_reset_at either; asking for a fresh /usage probe"
      return 2
    fi
    if [ -z "$e" ]; then
      SCHED_WHY_TXT="waiting: the budget is ${sp}% (fires at 10%); there is no session_reset_at, so only the fresh-budget gate can fire"
      return 1
    fi
    if [ -n "$blind" ]; then
      SCHED_WHY_TXT="waiting: the reset at $hhmm has not passed, and the fresh-budget gate is blind ($blind); a probe has been asked for"
      return 1
    fi
    SCHED_WHY_TXT="waiting: the budget is ${sp}% (fires at 10%) and the reset at $hhmm has not passed"
    return 1
  fi
  e="$(date -d "$at" +%s 2>/dev/null)"
  case "$e" in
    ''|*[!0-9]*) SCHED_WHY_TXT="STALLED: at: \"$at\" is not a time date -d understands"; return 2 ;;
  esac
  if [ "$now" -ge "$e" ]; then
    SCHED_WHY_TXT="due: the time $at passed"
    return 0
  fi
  SCHED_WHY_TXT="waiting: until $at, $(( (e - now + 59) / 60 ))m away"
  return 1
}

# ARE THIS ENTRY'S DEPENDENCIES FINISHED?
#
# `after: <slug>` holds an entry until that lane is done, and `after: a, b, c`
# holds it until ALL of them are. It exists because the release entry once
# depended on a PR merge landing first and there was no way to say so -- the
# only options were to launch it too early or to sit watching for the moment to
# launch it by hand. The LIST is what an orchestrator needs: "integrate the
# four lanes" is one entry waiting on four, not four entries waiting in a
# chain, and a chain would also serialise work that ran in parallel.
#
# FINISHED MEANS ONE OF TWO THINGS, in this order:
#   * its handover has been marked done (moved into done/ by handover.sh) --
#     the lane said so itself, which is the strong signal; or
#   * a window the tree knows about has EXITED without leaving an open
#     handover -- the work is over whether or not it went well.
# An open handover means the lane is still running: that file is written early
# and lives until `handover.sh done` moves it.
#
# There is deliberately NO TIMEOUT. A dependency that gives up and runs anyway
# is worse than one that waits, and a wait is now visible in three places
# (--check, the WHY line in the dashboard, and a log line when the verdict
# changes) rather than being the silence it would once have been.

# A duration in seconds as one short human figure, and the same for a file's age.
dur_hm() {
  local d="${1:-0}"
  case "$d" in ''|*[!0-9-]*) d=0 ;; esac
  [ "$d" -lt 0 ] && d=0
  if   [ "$d" -lt 3600 ];   then printf '%dm' $(( d / 60 ))
  elif [ "$d" -lt 172800 ]; then printf '%dh' $(( d / 3600 ))
  else                           printf '%dd' $(( d / 86400 )); fi
}
ago_hm() {
  local t n
  t="$(stat -c %Y "$1" 2>/dev/null)" || { printf '?'; return 0; }
  n="$(date +%s)"
  dur_hm $(( n - ${t:-0} ))
}

# ONE dependency, judged. The short reason goes to stdout; the verdict is the
# exit code: 0 finished, 1 still holding.
sched_dep_state() {
  local dep="$1" wid
  if [ -f "$HANDOVERS/done/STATUS-$dep.md" ]; then
    printf 'its handover is in done/'; return 0
  fi
  if [ -f "$HANDOVERS/STATUS-$dep.md" ]; then
    printf 'handover open %s ago, not marked done (handover.sh done %s)' \
      "$(ago_hm "$HANDOVERS/STATUS-$dep.md")" "$dep"
    return 1
  fi
  # ONLY A LANE THIS SCHEDULE LAUNCHED COUNTS. tree_adopt records any window
  # named like a slug as "(adopted)": an unrelated old window with the name
  # of the dependency must not hold -- or release -- a chain.
  if [ "$(tree_field "$dep" 6)" = "(adopted)" ]; then
    printf 'nothing launched it (an open window of that name is not its lane), and there is no handover for it'
    return 1
  fi
  wid="$(tree_field "$dep" 3)"
  case "$wid" in
    *:*)
      # Handed to another host: the row's window is "<host>:-" until that
      # host's tree arrives, and is never a local window. Not exited.
      printf 'it runs on %s and its handover is not marked done' "${wid%%:*}"; return 1 ;;
  esac
  if [ -n "$wid" ]; then
    if tree_live_windows | grep -qxF "$wid"; then
      printf 'its window %s is still open and it has written no handover' "$wid"; return 1
    fi
    printf 'its window %s has exited' "$wid"; return 0
  fi
  printf 'nothing by that name has launched, and there is no handover for it'
  return 1
}

# The slugs in an `after:` field. Comma or space separated, because both read
# naturally in a header line and neither can occur inside a slug.
sched_after_deps() {
  local list="${1//,/ }"
  printf '%s\n' $list
}

# The whole field, judged. 0 every named lane is finished, 1 at least one is
# still holding, 2 it can never resolve.
#
# The sentence names the FIRST lane still holding and how many are left, rather
# than all of them: that is the one to look at, and a verdict that lists four
# reasons is a verdict nobody reads. --check prints the per-lane breakdown when
# there is more than one.
sched_after_ok() {
  local list="$1" self="${2:-}" dep reason rc n=0 held=0 first="" firstwhy="" last=""
  SCHED_WHY_TXT=""
  [ -n "$list" ] || return 0
  local -a deps=()
  while IFS= read -r dep; do [ -n "$dep" ] && deps+=("$dep"); done < <(sched_after_deps "$list")
  n=${#deps[@]}
  [ "$n" -gt 0 ] || return 0
  # SELF-REFERENCE IN ANY POSITION, checked before anything is evaluated: an
  # entry that waits for itself can never fire, and finding that out from the
  # third slug of a list is no different from finding it out from the first.
  for dep in "${deps[@]}"; do
    if [ "$dep" = "$self" ]; then
      SCHED_WHY_TXT="STALLED: after: names this entry's own slug ($dep), which can never finish first"
      return 2
    fi
  done
  for dep in "${deps[@]}"; do
    reason="$(sched_dep_state "$dep")"; rc=$?
    last="$reason"
    [ "$rc" = 0 ] && continue
    held=$(( held + 1 ))
    [ -n "$first" ] || { first="$dep"; firstwhy="$reason"; }
  done
  if [ "$held" = 0 ]; then
    if [ "$n" = 1 ]; then SCHED_WHY_TXT="after ${deps[0]}: finished ($last)"
    else SCHED_WHY_TXT="after: all $n finished (${deps[*]})"; fi
    return 0
  fi
  if [ "$n" = 1 ]; then
    SCHED_WHY_TXT="blocked: waiting for $first -- $firstwhy"
  else
    SCHED_WHY_TXT="blocked: waiting for $held of $n -- next: $first, $firstwhy"
  fi
  return 1
}

# WHICH LANES ANY PENDING ENTRY WOULD TOUCH, as one space-delimited set built
# at most once per pass. Cheap because the answer is the same for every session
# in a pass, and a pass that never asks never pays for it.
#
# Three ways an entry names a lane: it IS that lane (its slug), it is the
# `resume-<lane>.md` the dashboard's "Schedule ➥resume" writes, or its `after:`
# is waiting for it. The basename goes in as well as the slug because a resume
# entry's SLUG is truncated to MAX_SLUG (32) characters while its filename is
# not -- `resume-` takes seven of them, so a lane whose own name is over 25
# keeps its name in the file and loses the tail of it in the slug.
#
# SCHED_UNDER, BUILT IN THE SAME LOOP, IS A FOURTH WAY -- AND KEPT APART. A
# pending entry's `window:` and `parent:` name the window it will open UNDER.
# FOUND on the orch-impl wave, 2026-09-24: its root window ended its turn with
# an open handover and eight entries written `window: orch-impl`, two still
# pending -- the integrate one `after:` seven lanes. Not one of them names
# orch-impl by slug, by resume- or by after:, so once it had sat idle for
# WATCHDOG_STRANDED (120) minutes it would go red and page the phone, for a
# window waiting exactly as designed. tests/test_notify_watchdog.sh drives
# that case in the sandbox and sees `stranded` without this set. So the
# stranded test asks both sets.
#
# It is not folded into SCHED_NAMED because tree_is_lane asks that set too, and
# there "named by an entry" means "this window IS a lane". `window:` is the one
# field that routinely names a window opened by hand (`window: status`, a
# `claude` window, a planning window with no handover), and a hand-made window
# must never be adopted into the tree for being somebody's insertion point.
# The stranded test cannot have that problem: it only runs for a window with an
# open handover, which is a lane already.
#
# `window:` is a tmux window name, which for a lane is its slug (tree_wname);
# old entries still carry the ➥ markers, stripped the way lane_slug_of strips
# a window's name, so the two sides compare the same string.
SCHED_NAMED=""
SCHED_UNDER=""
sched_named_slugs() {
  local f st b w p
  SCHED_NAMED=" "; SCHED_UNDER=" "
  [ -d "$SCHEDULES" ] || return 0
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    case "$f" in */README.md) continue ;; esac
    st="$(sched_field "$f" status)"
    [ "$st" = pending ] || continue
    b="$(basename "$f" .md)"
    SCHED_NAMED="$SCHED_NAMED$(sched_slug "$f") $b $(sched_after_deps "$(sched_field "$f" after)" | paste -sd' ' -) "
    w="$(lane_slug_of "$(sched_field "$f" window)")"
    p="$(sched_field "$f" parent)"
    SCHED_UNDER="$SCHED_UNDER${w:+$w }${p:+$p }"
  done
  return 0
}

# Is some pending entry going to touch this lane? Its own slug, the resume
# entry written for it, or an after: that names it.
sched_names_slug() {
  local slug="$1" r
  [ -n "$SCHED_NAMED" ] || sched_named_slugs
  case "$SCHED_NAMED" in *" $slug "*|*" resume-$slug "*) return 0 ;; esac
  r="$(sched_sanitise "resume-$slug")"
  case "$SCHED_NAMED" in *" $r "*) return 0 ;; esac
  return 1
}

# Is some pending entry going to open UNDER this window -- its window: or its
# parent: -- so that the window is waiting for it rather than forgotten? Only
# the stranded test asks this; see SCHED_UNDER above for why it is its own set.
sched_under_slug() {
  [ -n "$SCHED_NAMED" ] || sched_named_slugs
  case "$SCHED_UNDER" in *" $1 "*) return 0 ;; esac
  return 1
}

# WHAT A BRIEF NEEDS ON DISK: `inputs:`. A brief names the files it was
# written against -- a plan, a feedback note, another lane's report -- in
# prose, and assumes the machine it lands on has them. MEASURED on a wave
# handed to a second machine: one lane found seven of its inputs only on the
# machine that wrote the brief, started anyway, and guessed. So an entry may
# DECLARE them:
#
#   inputs: plans/wave-3.md, lanes-30/fw-voice/README.md
#
# paths relative to the folder the schedules live in (~/.code by default),
# separated by commas or blanks. Right before the launch -- on the machine
# that will run the lane: asked over ssh for a host: entry, and asked again
# by that machine's own watchdog -- each is tested, and if one is missing the
# lane is NOT started: the entry reads `blocked: inputs missing: ...` in the
# dashboard, the orchestrator is told once (inputs_tell), and it launches on
# the first pass that finds them all. Nothing is copied unless a person asks
# (--sync-inputs): a file that travels on its own is how a private one
# leaves.
#
# WHAT MAY NEVER BE LISTED. A security lane's tree and a private one are not
# inputs for anybody: a path with a component named sec-* or .private-sec*,
# or a sec lane's handover or questions file, is refused -- by `--check`
# (so by mux-lint), by the launch (STALLED: it can never run until the line
# is edited) and by --sync-inputs. So is anything that is not plainly inside
# the root: an absolute path, a ~, a `..`. Fail closed: a list that cannot be
# read as safe launches nothing.
INPUTS_ROOT="$(dirname "$SCHEDULES")"
INPUTS_TOLD="$STATE_DIR/inputs-told"
INPUTS_WHY=""; INPUTS_MISSING=""
sched_inputs() { sched_field "$1" inputs | tr ', \t' '\n\n\n' | sed '/^$/d'; }
# Why PATH may not be an input: the reason on stdout and 0, or 1 when it may.
input_refused() {
  local p="$1" c rest
  case "$p" in
    /*) printf 'an absolute path (inputs are relative to %s)' "~/$(rel_home "$INPUTS_ROOT")"; return 0 ;;
    '~'*) printf 'starts with ~ (inputs are relative to %s)' "~/$(rel_home "$INPUTS_ROOT")"; return 0 ;;
    *[!A-Za-z0-9._/+@%=-]*) printf 'a character outside A-Za-z0-9 . _ / + @ %% = - (no blanks, quotes or wildcards)'; return 0 ;;
  esac
  rest="$p/"
  while [ -n "$rest" ]; do
    c="${rest%%/*}"; rest="${rest#*/}"
    case "$c" in
      ..) printf 'a .. component (it could leave %s)' "~/$(rel_home "$INPUTS_ROOT")"; return 0 ;;
      sec-*|.private-sec*) printf 'private: %s is a security or private tree, which is never an input' "$c"; return 0 ;;
      STATUS-sec-*|QUESTIONS-sec-*) printf 'private: %s belongs to a security lane, which is never an input' "$c"; return 0 ;;
    esac
  done
  return 1
}
# inputs_check ENTRY [HOST]: 0 all there (or none declared); 1 some missing
# (INPUTS_MISSING, blocked); 2 a path that may not be listed (stalled); 3 the
# host did not answer (held). INPUTS_WHY is the sentence for the dashboard.
inputs_check() {
  local f="$1" h="${2:-local}" p why out line list=() miss=()
  INPUTS_WHY=""; INPUTS_MISSING=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if why="$(input_refused "$p")"; then INPUTS_WHY="STALLED: inputs: $p -- $why"; return 2; fi
    list+=("$p")
  done < <(sched_inputs "$f")
  [ ${#list[@]} -gt 0 ] || return 0
  if [ "$h" = local ]; then
    for p in "${list[@]}"; do [ -e "$INPUTS_ROOT/$p" ] || miss+=("$p"); done
  else
    # One ssh call for the whole list, and a last word that proves the loop
    # ran to its end: no answer is "could not check", never "all there".
    out="$(host_sh "$h" "for p in $(printf '%q ' "${list[@]}"); do [ -e $(far_path "$INPUTS_ROOT")/\"\$p\" ] || printf 'MISSING %s\\n' \"\$p\"; done; echo INPUTS-CHECKED" 2>/dev/null)" || out=""
    case "$out" in
      *INPUTS-CHECKED) ;;
      *) INPUTS_WHY="held: could not check this entry's inputs on $h (it did not answer)"; return 3 ;;
    esac
    while IFS= read -r line; do case "$line" in "MISSING "*) miss+=("${line#MISSING }") ;; esac; done <<<"$out"
  fi
  [ ${#miss[@]} -gt 0 ] || return 0
  INPUTS_MISSING="$(printf '%s, ' "${miss[@]}")"; INPUTS_MISSING="${INPUTS_MISSING%, }"
  INPUTS_WHY="blocked: inputs missing$([ "$h" != local ] && printf ' on %s' "$h"): $INPUTS_MISSING (${#miss[@]} of ${#list[@]}, under ~/$(rel_home "$INPUTS_ROOT"))"
  return 1
}
# THE ORCHESTRATOR IS TOLD ONCE per entry and list of missing files, through
# `mux-send orchestrator` -- this machine's configured orchestrator window
# (MUXTOPUS_ORCHESTRATOR), so the line cannot land in whichever window
# happens to be number 2 here -- and, where none is configured, in the
# entry's parent window. Neither: the dashboard and the log still say it.
inputs_tell() {
  local f="$1" h="${2:-local}" b key slug parent pane msg to=""
  [ "$DRY" != 1 ] || return 0
  b="$(basename "$f")"; key="$b"$'\t'"$h"$'\t'"$INPUTS_MISSING"
  grep -qxF -- "$key" "$INPUTS_TOLD" 2>/dev/null && return 0
  slug="$(sched_slug "$f")"
  msg="[muxtopus] Lane $slug is NOT started -- $INPUTS_WHY. It launches on the first watchdog pass that finds them all$([ "$h" != local ] && printf ' on %s' "$h"). $([ "$h" != local ] && printf 'To copy the ones this machine has: %s --sync-inputs %s (never a private path).' "$SELF" "$f")"
  if "$WD_SRC/mux-send" orchestrator "$msg" >/dev/null 2>&1; then to="the orchestrator window"
  else
    parent="$(sched_parent "$f")"
    # The tree's pane for it: this runs before the pass has scanned the windows.
    [ -n "$parent" ] && pane="$(tree_field "$parent" 4)"
    case "${pane:-}" in %*) "$WD_SRC/mux-send" "$pane" "$msg" >/dev/null 2>&1 && to="its parent $parent" ;; esac
  fi
  { grep -vF -- "$b"$'\t' "$INPUTS_TOLD" 2>/dev/null; printf '%s\n' "$key"; } > "$INPUTS_TOLD.tmp" && mv -f "$INPUTS_TOLD.tmp" "$INPUTS_TOLD"
  if [ -n "$to" ]; then log "schedule $b: told $to: $INPUTS_WHY"
  else log "schedule $b: nobody could be told (no MUXTOPUS_ORCHESTRATOR window, no parent window): $INPUTS_WHY"; fi
}
inputs_clear() {   # the entry launched, or has no missing input any more
  local b; b="$(basename "$1")"
  grep -qF -- "$b"$'\t' "$INPUTS_TOLD" 2>/dev/null || return 0
  grep -vF -- "$b"$'\t' "$INPUTS_TOLD" > "$INPUTS_TOLD.tmp"; mv -f "$INPUTS_TOLD.tmp" "$INPUTS_TOLD"
}
# --sync-inputs ENTRY: copy the entry's inputs to the host it runs on. By
# hand, on purpose (see above). Per path: refused (never copied), not here
# either, or copied -- with the private names excluded INSIDE a listed
# folder too, and a path that resolves (through a link) to somewhere a
# refused name would be is refused like the name itself.
inputs_sync() {
  local f="$1" h p why rp root rsh rc=0 n=0 any=0
  [ -f "$f" ] || { echo "--sync-inputs: no such entry: $f" >&2; return 2; }
  h="$(sched_field "$f" host)"; [ -n "$h" ] || h="${MUXTOPUS_LANE_HOST:-}"; h="${h%:held}"
  case "$h" in ''|-|local) echo "--sync-inputs: $(basename "$f") runs on this machine (no host:): nothing to copy" >&2; return 2 ;; esac
  mux_host_ssh "$h" || { echo "--sync-inputs: no host '$h' in hosts.conf" >&2; return 2; }
  rsh="$(printf '%q ' "${MUX_HOST_SSH[@]:0:${#MUX_HOST_SSH[@]}-1}")"
  root="$(readlink -f "$INPUTS_ROOT")"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    any=1
    if why="$(input_refused "$p")"; then echo "refused  $p -- $why"; rc=1; continue; fi
    [ -e "$INPUTS_ROOT/$p" ] || { echo "not here $p -- it is missing on this machine too"; rc=1; continue; }
    rp="$(readlink -f "$INPUTS_ROOT/$p")"
    case "$rp" in
      "$root"/*) if why="$(input_refused "${rp#"$root"/}")"; then echo "refused  $p -- it resolves to ${rp#"$root"/}: $why"; rc=1; continue; fi ;;
      *) echo "refused  $p -- it resolves to a place outside ~/$(rel_home "$INPUTS_ROOT")"; rc=1; continue ;;
    esac
    if ( cd "$INPUTS_ROOT" && rsync -a --relative --exclude 'sec-*' --exclude '.private-sec*' --exclude 'STATUS-sec-*' --exclude 'QUESTIONS-sec-*' \
           -e "$rsh" "./$p" "${MUX_HOST_SSH[-1]}:$(rel_home "$INPUTS_ROOT")/" ) </dev/null >/dev/null 2>&1; then
      echo "copied   $p -> $h"; n=$(( n + 1 ))
    else echo "failed   $p -- rsync to $h did not succeed"; rc=1; fi
  done < <(sched_inputs "$f")
  [ "$any" = 1 ] || { echo "--sync-inputs: $(basename "$f") declares no inputs:" >&2; return 2; }
  [ "$n" -gt 0 ] && log "schedule $(basename "$f"): --sync-inputs copied $n input(s) to $h"
  return "$rc"
}

# Record a verdict for one entry, and LOG IT ONLY WHEN IT CHANGES.
#
# Every pass republishes the whole table for the dashboard; the log gets a line
# the first time an entry starts saying something new. That is the difference
# between a stall you can see and a stall nobody ever hears about -- and
# between one log line and 2,880 a day.
sched_note() {
  local f="$1" verdict="$2" why="$3" b prev
  b="$(basename "$f")"
  prev="$(awk -F'\t' -v b="$b" '$1==b{v=$2"|"$3} END{print v}' "$SCHED_WHY" 2>/dev/null)"
  printf '%s\t%s\t%s\t%s\n' "$b" "$verdict" "$why" "$(date +%s)" >> "$SCHED_WHY.tmp"
  [ "$prev" = "$verdict|$why" ] && return 0
  case "$verdict" in
    stalled|blocked) log "schedule $b: $why" ;;
  esac
  return 0
}

# A stalled `at: reset` entry is the one case where a probe is worth starting
# on its own: the entry is waiting on a number the cache does not have, and
# without one it waits forever. Bounded by its own clock so a permanently
# broken usage read costs one probe per quarter hour, not one per pass.
sched_request_probe() {
  local last=0 now
  [ -x "$SCRIPT_DIR/claude-usage.sh" ] || return 0
  [ -f "$MUX_CONFIG_DIR/.credentials.json" ] || return 0
  [ -f "$SCHED_PROBE_AT" ] && read -r last < "$SCHED_PROBE_AT" 2>/dev/null
  now="$(date +%s)"
  [ $(( now - ${last:-0} )) -lt "$SCHED_PROBE_EVERY" ] && return 0
  printf '%s\n' "$now" > "$SCHED_PROBE_AT"
  log "schedule: asking for a /usage probe -- an 'at: reset' entry has no readable budget"
  # In the FOREGROUND, like the hourly probe at the end of a pass: a probe is
  # about four seconds against a thirty second interval, and a backgrounded one
  # would have to be reaped by a loop that is already waiting on its own sleep.
  if [ -n "$MUX_PROFILE" ]; then
    "$SCRIPT_DIR/claude-usage.sh" --profile "$MUX_PROFILE" --ensure 1 >/dev/null 2>&1
  else
    "$SCRIPT_DIR/claude-usage.sh" --ensure 1 >/dev/null 2>&1
  fi
  return 0
}

# ------------------------------------------------------- the memory guard
# IS THERE ROOM FOR ONE MORE WINDOW? Sets MEM_HELD (1: hold every due entry),
# MEM_WHY (the sentence a held entry carries), MEM_STATE and MEM_SINCE, and
# republishes $MEMORY for the dashboard's badge. One awk over meminfo, run
# wherever the schedules are judged: once a pass, and again on each nudge.
#
# LOW IS EITHER HALF: MemAvailable under WATCHDOG_MEM_MIN_GB, or swap more
# than WATCHDOG_SWAP_MAX_PCT used. MemAvailable, not MemFree: the kernel's own
# estimate of what can be handed out without swapping, page cache included.
# MemFree on this box reads 12 GB with 19 GB available.
#
# IT RECOVERS WITH A MARGIN: 0.5 GB above the minimum and 2 points under the
# swap limit. Otherwise a machine sitting on the line flips every pass. Each
# flip would launch one more held window, and that window's own claude
# (~450 MB) is what pushes the machine back under.
#
# A MEMINFO THAT CANNOT BE READ HOLDS NOTHING. The guard protects the machine
# from new windows; it is not a reason to stop scheduling. `unknown` is
# published, so the dashboard can say the guard is blind instead of drawing
# nothing at all.
#
# `mem_check peek` judges without publishing or logging: --check is read-only.
MEM_HELD=0; MEM_WHY=""; MEM_STATE=""; MEM_SINCE=""; MEM_REASON=""
mem_check() {
  local peek="${1:-}" now pstate="" psince="" d1 d2 d3 out avail stot sused agb spct=0
  local min max min_kb state since reason="" tripped="" sw_on=0
  MEM_HELD=0; MEM_WHY=""; MEM_REASON=""
  now="$(date +%s)"
  [ -f "$MEMORY" ] && IFS=$'\t' read -r d1 d2 d3 pstate psince _ < "$MEMORY" 2>/dev/null
  min="$MEM_MIN_GB"; case "$min" in ''|*[!0-9]*) min=4 ;; esac
  max="$SWAP_MAX_PCT"; case "$max" in ''|*[!0-9]*) max=80 ;; esac
  min_kb=$(( min * 1048576 ))
  if [ "$MEM_GUARD" != on ]; then
    state=off; avail=0; reason="WATCHDOG_MEM_GUARD=$MEM_GUARD"
  elif ! out="$(awk '/^MemAvailable:/{a=$2} /^SwapTotal:/{t=$2} /^SwapFree:/{f=$2}
                     END{if (a == "") exit 1; printf "%d %d %d %.1f\n", a, t, t-f, a/1048576}' \
                    "$MEMINFO" 2>/dev/null)"; then
    state=unknown; avail=0; reason="no MemAvailable could be read from $MEMINFO"
  else
    read -r avail stot sused agb <<<"$out"
    [ "${stot:-0}" -gt 0 ] && spct=$(( (sused * 100 + stot / 2) / stot ))
    [ "$max" -gt 0 ] && [ "$max" -lt 100 ] && [ "${stot:-0}" -gt 0 ] && sw_on=1
    if [ "$min" -gt 0 ] && [ "$avail" -lt "$min_kb" ]; then
      tripped="$agb GB available, under WATCHDOG_MEM_MIN_GB=$min"
    fi
    if [ "$sw_on" = 1 ] && [ "$spct" -gt "$max" ]; then
      tripped="${tripped:+$tripped; }swap ${spct}% used, over WATCHDOG_SWAP_MAX_PCT=$max"
    fi
    if [ -n "$tripped" ]; then
      state=low; reason="$tripped"
    elif [ "$pstate" = low ] \
         && { { [ "$min" -gt 0 ] && [ "$avail" -lt $(( min_kb + 524288 )) ]; } \
              || { [ "$sw_on" = 1 ] && [ "$spct" -gt $(( max - 2 )) ]; }; }; then
      # Back over the line but not past the margin: still low, and it says
      # what it is waiting for rather than repeating a threshold it now meets.
      state=low
      reason="recovering: $agb GB available, swap ${spct}% -- waiting for"
      [ "$min" -gt 0 ] && reason+=" ${min}.5 GB"
      [ "$min" -gt 0 ] && [ "$sw_on" = 1 ] && reason+=" and"
      [ "$sw_on" = 1 ] && reason+=" swap at most $(( max - 2 ))%"
    else
      state=ok; reason="$agb GB available, swap ${spct}%"
    fi
  fi
  since="$now"
  [ "$state" = "$pstate" ] && [ -n "$psince" ] && since="$psince"
  if [ -z "$peek" ] && [ "$state" != "$pstate" ]; then
    case "$state" in
      low) log "memory low: holding new launches -- $reason" ;;
      ok)  [ "$pstate" = low ] && log "memory recovered: $reason -- held launches go ahead"
           rm -f "$MEM_TOLD" ;;
      unknown) log "memory guard blind: $reason -- nothing is held" ;;
    esac
  fi
  [ -z "$peek" ] && printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$now" "$avail" "$spct" "$state" "$since" "$reason" \
    > "$MEMORY.tmp" 2>/dev/null && mv "$MEMORY.tmp" "$MEMORY" 2>/dev/null
  MEM_STATE="$state"; MEM_SINCE="$since"; MEM_REASON="$reason"
  if [ "$state" = low ]; then
    MEM_HELD=1
    MEM_WHY="held: memory -- $reason; launches by itself once memory recovers (WATCHDOG_MEM_GUARD=off to stop holding)"
  fi
  return 0
}

# THE DEV SERVERS ON THIS MACHINE, one line per process group and folder:
#   pgid <TAB> cwd
# The same four hints the dashboard's lanes table uses (dashboard/core.py
# SERVER_HINTS). `npm run dev` and the vite it spawns are two processes in one
# group with one cwd, so they are listed once. Each cmdline is read with a
# builtin, so a /proc of four hundred processes costs no forks; only a match
# costs one, for its cwd.
mem_dev_servers() {
  local d pid cmd st pg cwd
  local -a args
  local -A seen=()
  for d in "$PROC"/[0-9]*; do
    pid="${d#"$PROC"/}"
    mapfile -d '' -t args < "$d/cmdline" 2>/dev/null || continue
    cmd="${args[*]}"
    case "$cmd" in
      *node_modules/.bin/vite*|*"vite dev"*|*"npm run dev"*|*"npm exec vite"*) ;;
      *) continue ;;
    esac
    read -r st < "$d/stat" 2>/dev/null || continue
    st="${st##*) }"; read -r _ _ pg _ <<<"$st"
    cwd="$(readlink "$d/cwd" 2>/dev/null)" || continue
    # BY GROUP AND FOLDER, not group alone: a server backgrounded from a
    # non-interactive shell stays in that shell's group, so two servers one
    # session started in two worktrees share a pgid and are still two.
    [ -n "$pg" ] && [ -z "${seen[$pg/$cwd]-}" ] || continue
    seen[$pg/$cwd]=1
    printf '%s\t%s\n' "$pg" "$cwd"
  done
}

# TELL THE NEWEST LANES TO STOP THEIR DEV SERVERS (WATCHDOG_MEM_STOP_DEV=N).
#
# WHOSE SERVER IS IT: a server belongs to the session whose cwd is the
# longest prefix of the server's cwd. A lane works in its own worktree and
# starts vite there; a planning window sitting in the parent folder matches
# every server under it and must never take one from the lane that owns it.
# NEWEST is the claude process's start time (/proc/<pid>/stat field 22), read
# with a builtin.
#
# Each session is told ONCE per low-memory episode, through the same directive
# file the wind-down uses: the PostToolUse hook hands it over at the session's
# next tool call, without typing into a pane that is busy composing. A
# session opted out of monitoring is never told. While memory stays low the
# N newest lanes that still OWN a server are asked again each pass, so a lane
# that complied makes room for the next-newest; one that already heard is
# not told twice.
mem_stop_dev() {
  local n="$MEM_STOP_DEV" servers sessions sid name cwd pid mo st start told dirs
  local -a _f
  case "$n" in ''|*[!0-9]*|0) return 0 ;; esac
  [ "$DRY" = 1 ] && return 0
  [ -s "$STATUS" ] || return 0
  servers="$(mem_dev_servers)"
  [ -n "$servers" ] || return 0
  sessions=""
  # By awk, not by read's own splitting: a tab is whitespace to IFS, so an
  # empty column (JOB, on every window that is not a background job) would
  # collapse into its neighbour and shift every field after it.
  while IFS=$'\t' read -r sid name cwd mo pid; do
    [ -n "$sid" ] && [ -n "$cwd" ] && [ "$cwd" != - ] || continue
    start=0
    if read -r st < "$PROC/$pid/stat" 2>/dev/null; then
      st="${st##*) }"; read -r -a _f <<<"$st"; start="${_f[19]:-0}"
    fi
    # An opted-out session still OWNS its server -- it is only never told.
    # Dropped here instead, its server would fall to whichever window sits
    # in the parent folder, which is exactly who must never get it.
    sessions+="C"$'\t'"$sid"$'\t'"$name"$'\t'"$cwd"$'\t'"$start"$'\t'"$mo"$'\n'
  done < <(awk -F'\t' '{print $1 "\t" $2 "\t" $16 "\t" $18 "\t" $19}' "$STATUS")
  [ -n "$sessions" ] || return 0
  told="$(awk -F'\t' -v s="$MEM_SINCE" '$2==s{print $1}' "$MEM_TOLD" 2>/dev/null)"
  while IFS=$'\t' read -r sid name dirs; do
    [ -n "$sid" ] || continue
    grep -qxF "$sid" <<<"$told" && continue
    mkdir -p "$DIRECTIVES"
    printf '%s\n' "Memory is low on this machine ($MEM_REASON), so new windows are held until it recovers. Stop the dev server you left running in $dirs now -- \`lane-dev stop <port>\` if lane-dev started it, otherwise kill that process group -- and start one again only for a proof run, stopping it right after." \
      >> "$DIRECTIVES/$sid"
    printf '%s\t%s\n' "$sid" "$MEM_SINCE" >> "$MEM_TOLD"
    log "memory low: told $name (${sid:0:8}) to stop its dev server in $dirs"
  done < <({ printf '%s\n' "$servers" | sed 's/^/S\t/'; printf '%s' "$sessions"; } | awk -F'\t' -v n="$n" '
    $1=="C" { sid[++c]=$2; nm[c]=$3; cw[c]=$4; st[c]=$5+0; mo[c]=$6; next }
    $1=="S" { sv[++s]=$3; next }
    END {
      for (i = 1; i <= s; i++) {
        best = 0
        for (j = 1; j <= c; j++) {
          if (sv[i] != cw[j] && index(sv[i], cw[j] "/") != 1) continue
          if (!best || length(cw[j]) > length(cw[best]) \
              || (length(cw[j]) == length(cw[best]) && st[j] > st[best])) best = j
        }
        if (best) own[best] = (own[best] ? own[best] ", " : "") sv[i]
      }
      # newest first: a selection sort over at most a few dozen sessions
      for (k = 0; k < n; k++) {
        pick = 0
        for (j = 1; j <= c; j++) if ((j in own) && mo[j] != 1 && !(j in done) && (!pick || st[j] > st[pick])) pick = j
        if (!pick) break
        done[pick] = 1
        print sid[pick] "\t" nm[pick] "\t" own[pick]
      }
    }')
  return 0
}

# ------------------------------------------------------- the budget guard
# HOW MUCH OF THE ACCOUNT'S BUDGET IS LEFT, AND MAY ONE MORE WINDOW START?
# budget_check sets the BG_* figures below; budget_gate answers one entry;
# budget_publish writes $BUDGET_FILE for the dashboard. docs/budget.md is the
# user's half of all this, with the measurement the presets came from.

# THE PLAN, from the account's own credentials. rateLimitTier says what the
# limits ARE (default_claude_max_5x); subscriptionType only what is billed --
# the work account on this box is subscriptionType "team" with the max_5x
# tier, so the tier is read first. Once per daemon process: a plan does not
# change between passes, and a config edit re-execs the daemon anyway.
BUDGET_DETECTED=""; BUDGET_DETECTED_SRC=""
budget_detect() {
  [ -n "$BUDGET_DETECTED" ] && return 0
  local c="$MUX_CONFIG_DIR/.credentials.json" tier sub
  tier="$(mux_json -r '.claudeAiOauth.rateLimitTier // empty' "$c" 2>/dev/null)"
  sub="$(mux_json -r '.claudeAiOauth.subscriptionType // empty' "$c" 2>/dev/null)"
  case "$tier" in
    *max_20x*) BUDGET_DETECTED=max20x ;;
    *max_5x*)  BUDGET_DETECTED=max5x ;;
    *) case "$sub" in
         pro)             BUDGET_DETECTED=pro ;;
         team|enterprise) BUDGET_DETECTED=team ;;
       esac ;;
  esac
  if [ -n "$BUDGET_DETECTED" ]; then
    BUDGET_DETECTED_SRC="detected (${tier:-$sub})"
  else
    # A GUESS, AND SAID TO BE ONE. No tier means no login yet, or a CLI that
    # stopped writing it; the Max 5x numbers are the measured ones.
    BUDGET_DETECTED=max5x
    BUDGET_DETECTED_SRC="not detected (${sub:-no subscription} without a rateLimitTier) -- the max5x numbers"
  fi
}

# THE PRESETS: lanes hold% lane%/h start% day% wave.
#
# MAX 5X IS MEASURED, on this box over the eight days to 2026-10-06 (25,027
# API messages, each counted once, priced API-equivalent and calibrated
# against the hourly usage.log readings): 1% of the 5-hour window is $2.19,
# one active lane-hour of Opus 5.5 a median 6.3% and a mean 8.2% of it, a
# fresh or cold lane's first fifteen minutes 3.5%, a week about 7.5 windows.
# So: four working windows burn ~25%/h and a window lasts ~4 hours at the cap;
# hold at 70 leaves an hour of that for what is already running; a wave of two
# cold starts is ~7%.
#
# THE OTHERS ARE SCALED, NOT MEASURED -- by the session multipliers Anthropic
# publishes (Pro 1, Max 5x 5, Max 20x 20). Team is taken as Max 5x because
# the one Team account here carries the max_5x tier. custom starts from Max
# 5x and expects its knobs to be set.
budget_preset() {
  case "$1" in
    pro)    BP=(1 60 40 17 14 1) ;;
    max20x) BP=(12 80 2 1 14 6) ;;
    *)      BP=(4 70 8 4 14 2) ;;
  esac
}
# A knob, or the preset's number when the knob is unset or not a number.
budget_knob() {
  case "$1" in ''|-|*[!0-9]*) printf -v "$3" '%s' "$2" ;; *) printf -v "$3" '%s' "$1" ;; esac
}
budget_resolve() {
  local plan="$BUDGET_PLAN_CFG"
  BG_PLAN_SRC="WATCHDOG_BUDGET_PLAN=$plan"
  case "$plan" in
    pro|max5x|max20x|team|custom) ;;
    *) budget_detect; plan="$BUDGET_DETECTED"; BG_PLAN_SRC="$BUDGET_DETECTED_SRC" ;;
  esac
  BG_PLAN="$plan"
  budget_preset "$plan"
  budget_knob "${WATCHDOG_BUDGET_LANES:-}"     "${BP[0]}" BG_LANES
  budget_knob "${WATCHDOG_BUDGET_HOLD_PCT:-}"  "${BP[1]}" BG_HOLD
  budget_knob "${WATCHDOG_BUDGET_LANE_PCT:-}"  "${BP[2]}" BG_LANE_PCT
  budget_knob "${WATCHDOG_BUDGET_START_PCT:-}" "${BP[3]}" BG_START
  budget_knob "${WATCHDOG_BUDGET_DAY_PCT:-}"   "${BP[4]}" BG_DAY
  budget_knob "${WATCHDOG_BUDGET_WAVE:-}"      "${BP[5]}" BG_WAVE
  budget_knob "$BUDGET_CKPT_MIN"  30     BG_CKPT
  budget_knob "$BUDGET_WAVE_MIN"  10     BG_WAVE_MIN
  budget_knob "$BUDGET_FRESH_CTX" 250000 BG_FRESH_CTX
  budget_knob "$BUDGET_PROBE_MIN" 15     BG_PROBE
}

# PRIORITY CLASSES, from an entry's `priority:` field. Absent is p1: an entry
# nobody labelled is ordinary work, not the first thing to drop.
#
#   release  release-gating work: held LAST, wound down LAST, resumed FIRST
#   p1       ordinary work
#   ops      sweeps and housekeeping: cheap, but they can wait for a p1
#   p2       nice-to-have: held first, wound down first, resumed last
#
# ONE SHIFT TABLE moves both lines: the hold line (WATCHDOG_BUDGET_HOLD_PCT)
# and the wind-down line (WATCHDOG_HARD_PCT). A p2 lane is held 10 points
# earlier and told to checkpoint 10 points earlier; a release lane 10 later.
budget_prio_norm() {
  local v="${1,,}"
  case "$v" in
    release|release-gating|release-gate|gating|p0) printf release ;;
    p2|low)  printf p2 ;;
    ops|op)  printf ops ;;
    *)       printf p1 ;;
  esac
}
budget_prio_shift() {
  case "$1" in release) printf 10 ;; ops) printf -- -5 ;; p2) printf -- -10 ;; *) printf 0 ;; esac
}
budget_prio_rank() {
  case "$1" in release) printf 0 ;; ops) printf 2 ;; p2) printf 3 ;; *) printf 1 ;; esac
}
budget_prio_of_entry() { budget_prio_norm "$(sched_field "$1" priority)"; }
# A running window's class: the entry that launched it (tree.tsv column 6),
# else p1 -- a window opened by hand has no entry to ask.
budget_prio_of_slug() {
  local b; b="$(tree_field "$1" 6)"
  case "$b" in
    *.md) if [ -f "$SCHEDULES/$b" ]; then budget_prio_of_entry "$SCHEDULES/$b"; return 0; fi ;;
  esac
  printf p1
}

# THE WEEK. Sets BG_WEEK (the reading), BG_WEEK_RESET_AT, BG_WEEK_START,
# BG_RESETS_USED, BG_WEEK_EFF and BG_WEEK_ALLOWED; all empty when the week
# cannot be read, which holds nothing.
#
# A MANUAL RESET IS BUDGET ALREADY SPENT. The claude.ai reset button empties
# the week without moving its reset date, so a week that reads 33% after one
# press has really used 133% of a week's allowance -- and pacing against the
# 33 would let it end on Tuesday again. MEASURED 2026-10-06 07:19 in
# usage.log: week 100% -> 5%, "resets Oct 10" on both sides. So: the week %
# falling by 40 points or more between two readings whose reset DATE is the
# same is a manual reset (a natural one moves the date a week). Ones the log
# could not see -- a reset pressed and spent between two readings -- are
# recorded by hand with --budget-reset-spent.
#
# AND THE OBSERVED SESSION RATE, from the same read: the last two readings,
# if they belong to one 5-hour window and are ten minutes or more apart.
BG_OBS_RATE=""
budget_week() {
  local now="$1" wp wr e ws n=0 hand=0 out t1 s1 r1 t2 s2 r2 e1 e2 d1 d2
  BG_WEEK=""; BG_WEEK_RESET_AT=""; BG_WEEK_START=""; BG_RESETS_USED=0
  BG_WEEK_EFF=""; BG_WEEK_ALLOWED=""; BG_OBS_RATE=""
  wp="$(usage_val week_pct)"; wp="${wp%%.*}"
  wr="$(usage_val week_reset)"
  case "$wp" in ''|*[!0-9]*) wp="" ;; esac
  # A BLIND READING NEVER HOLDS BY ITSELF: a week figure older than
  # WATCHDOG_USAGE_STALE (or with no stamp) is dropped, so a probe that has
  # failed for days cannot keep a week=100% in force.
  case "$(usage_age_min)" in -1) wp="" ;; *) [ "$(usage_age_min)" -gt "$USAGE_STALE" ] && wp="" ;; esac
  e=""
  if [ -n "$wr" ]; then
    # "Oct 10, 16:59" carries no year: a date more than eight days behind
    # is next year's.
    e="$(date -d "${wr/,/}" +%s 2>/dev/null)"
    if [ -n "$e" ] && [ "$e" -lt $(( now - 8 * 86400 )) ]; then
      e="$(date -d "${wr/,/} next year" +%s 2>/dev/null)"
    fi
  fi
  ws=""
  [ -n "$e" ] && ws="$(date -d "@$(( e - 7 * 86400 ))" '+%F %T' 2>/dev/null)"
  out="$(tail -n 4000 "$USAGE_LOG" 2>/dev/null | awk -F'\t' -v ws="$ws" '
    $2 ~ /^session=/ && $4 ~ /^week=/ {
      s = $2; sub(/^session=/, "", s); sub(/%$/, "", s)
      w = $4; sub(/^week=/, "", w);    sub(/%$/, "", w)
      r = $3; sub(/^resets=/, "", r)
      d = $5; sub(/^resets=/, "", d);  sub(/,.*/, "", d)
      if (s !~ /^[0-9]+$/ || w !~ /^[0-9]+$/) next
      if (ws != "" && pw != "" && pw + 0 >= 50 && w + 0 <= pw - 40 && d == pd && $1 >= ws) n++
      pw = w; pd = d
      t1 = t2; s1 = s2; r1 = r2; t2 = $1; s2 = s; r2 = r
    }
    END { printf "%d\t%s\t%s\t%s\t%s\t%s\t%s", n, t1, s1, r1, t2, s2, r2 }')"
  IFS=$'\t' read -r n t1 s1 r1 t2 s2 r2 <<<"$out"
  # The observed rate: same window (the reset clock within two minutes --
  # the panel rounds, 16:59 and 17:00 are one window), not falling.
  case "$r1$r2" in [0-9][0-9]:[0-9][0-9][0-9][0-9]:[0-9][0-9]) ;; *) r1="" ;; esac
  if [ -n "$t1" ] && [ -n "$r1" ] && [ "${s2:-0}" -ge "${s1:-0}" ] 2>/dev/null; then
    d1=$(( 10#${r1%%:*} * 60 + 10#${r1##*:} ))
    d2=$(( 10#${r2%%:*} * 60 + 10#${r2##*:} ))
    # 23:59 and 00:00 are one window too.
    d1=$(( (d1 - d2 + 1440) % 1440 ))
    if [ "$d1" -le 2 ] || [ "$d1" -ge 1438 ]; then
      e1="$(date -d "$t1" +%s 2>/dev/null)"; e2="$(date -d "$t2" +%s 2>/dev/null)"
      if [ -n "$e1" ] && [ -n "$e2" ] && [ $(( e2 - e1 )) -ge 600 ]; then
        BG_OBS_RATE=$(( (s2 - s1) * 3600 / (e2 - e1) ))
      fi
    fi
  fi
  [ -n "$wp" ] && [ -n "$e" ] || return 0
  BG_WEEK="$wp"; BG_WEEK_RESET_AT="$e"; BG_WEEK_START=$(( e - 7 * 86400 ))
  [ -f "$BUDGET_RESETS" ] && hand="$(awk -F'\t' -v ws="$BG_WEEK_START" '$1+0 >= ws {k++} END {print k+0}' "$BUDGET_RESETS" 2>/dev/null)"
  BG_RESETS_USED=$(( ${n:-0} + ${hand:-0} ))
  BG_WEEK_EFF=$(( wp + 100 * BG_RESETS_USED ))
  # THE PACE: DAY_PCT a day, with one day in hand so a week that starts busy
  # is not held on its first morning. 14 a day is 98 by the reset.
  BG_WEEK_ALLOWED=$(( BG_DAY * ( (now - BG_WEEK_START) / 3600 + 24 ) / 24 ))
}

# THE WHOLE PICTURE, once per judgement. Sets:
#   BG_ON          1 when the guard holds anything at all
#   BG_RUNNING     windows working now, plus starts since status.tsv was taken
#   BG_EST         the session % NOW, estimated; "" when blind
#   BG_EST_SRC     how it was arrived at, in words
#   BG_BLIND       why there is no estimate, or ""
#   BG_RESET_AT    the 5-hour window's reset epoch, or ""
#   BG_RATE        %/h the estimate runs at; BG_RATE_SRC says which rate
#   BG_EXHAUST_AT  when the window runs out at that rate, "" if not before the reset
#
# THE ESTIMATE IS WHY THIS IS NOT JUST A THRESHOLD ON usage.tsv. A reading is
# taken every WATCHDOG_USAGE_EVERY minutes (60), and the storm this guard
# exists for spent 61% in fifteen of them: a line drawn on the last reading
# would have been crossed four times over before it was read again. So the
# figure judged is the reading PLUS the burn since it, at the faster of two
# rates: the one observed between the last two readings, and the working
# windows times WATCHDOG_BUDGET_LANE_PCT -- which reacts the moment more
# windows start, before any reading can. Conservative on purpose: it holds
# early rather than late. The panel says it is an estimate, and how made.
budget_check() {
  local now sp at e age el base st_at rmod
  now="$(date +%s)"
  budget_resolve
  BG_ON=0; [ "$BUDGET" = on ] && BG_ON=1
  BG_NOW="$now"
  # A FINISHED LANE IS NOT ONE OF THE CAP'S WINDOWS, even while its pane still
  # reads working: `handover.sh done` was run, and what is left of its turn is
  # the closing summary. MEASURED 2026-10-22: finished lanes (53-scale,
  # 49-int) kept their windows, and queued entries were held behind them.
  # getline on the done/ file is a test for its existence that forks nothing.
  BG_WORKING="$(awk -F'\t' -v h="$HANDOVERS" '
    $6 != "working" { next }
    { s = $2; gsub(/➥/, "", s); fin = 0
      if (s != "" && s != "-" && (getline l < (h "/STATUS-" s ".md")) < 0) {
        if ((getline l < (h "/done/STATUS-" s ".md")) >= 0) fin = 1
        close(h "/done/STATUS-" s ".md")
      }
      close(h "/STATUS-" s ".md")
      if (!fin) n++ }
    END {print n+0}' "$STATUS" 2>/dev/null)"
  BG_WORKING="${BG_WORKING:-0}"
  st_at="$(stat -c %Y "$STATUS" 2>/dev/null || echo 0)"
  BG_RUNNING=$(( BG_WORKING + $(awk -F'\t' -v t="$st_at" '$1 + 0 > t {n++} END {print n+0}' "$BUDGET_STARTS" 2>/dev/null || echo 0) ))
  BG_WAVED="$(awk -F'\t' -v t=$(( now - BG_WAVE_MIN * 60 )) '$1 + 0 > t && ($2 == "wave" || $2 == "resume") {n++} END {print n+0}' "$BUDGET_STARTS" 2>/dev/null)"
  BG_WAVED="${BG_WAVED:-0}"

  usage_pick
  budget_week "$now"
  BG_EST=""; BG_EST_SRC=""; BG_BLIND=""; BG_RATE=0; BG_RATE_SRC=""; BG_EXHAUST_AT=""
  sp="$(usage_val session_pct)"; sp="${sp%%.*}"
  at="$(usage_val at)"; e="$(usage_val session_reset_at)"
  case "$sp" in ''|*[!0-9]*) sp="" ;; esac
  case "$at" in ''|*[!0-9]*) at="" ;; esac
  case "$e" in ''|*[!0-9]*) e="" ;; esac
  BG_RESET_AT="$e"
  BG_NO_SESSION=0
  if usage_no_session; then
    # Not blind: there is nothing to estimate. BG_EST stays empty, so
    # budget_gate skips the session line and the checkpoint test, and the
    # cap, the waves and the week hold exactly as they do today.
    BG_NO_SESSION=1
  elif [ -z "$sp" ] || [ -z "$at" ]; then
    BG_BLIND="no session reading in $USAGE"
  else
    age=$(( (now - at) / 60 ))
    if [ "$age" -gt "$USAGE_STALE" ]; then
      BG_BLIND="the ${sp}% reading is ${age}m old, past WATCHDOG_USAGE_STALE=${USAGE_STALE}m"
    fi
  fi
  rmod=$(( BG_RUNNING * BG_LANE_PCT ))
  BG_RATE="$rmod"; BG_RATE_SRC="$BG_RUNNING working x ${BG_LANE_PCT}%/h"
  if [ -n "$BG_OBS_RATE" ] && [ "$BG_OBS_RATE" -gt "$rmod" ]; then
    BG_RATE="$BG_OBS_RATE"; BG_RATE_SRC="observed between the last two readings"
  fi
  [ -z "$BG_BLIND" ] || return 0
  [ "$BG_NO_SESSION" = 0 ] || return 0
  if [ -n "$e" ] && [ "$now" -ge "$e" ] && [ "$at" -lt "$e" ]; then
    # The window has reset since the reading: it starts again from nothing.
    # The next reading (asked for every WATCHDOG_BUDGET_PROBE_MIN while
    # anything works) replaces this with a measured figure.
    base=0; el=$(( now - e ))
    BG_EST_SRC="the window reset at $(date -d "@$e" '+%H:%M'), + ${BG_RATE}%/h since"
    BG_RESET_AT=$(( e + 5 * 3600 ))
  else
    base="$sp"; el=$(( now - at ))
    BG_EST_SRC="read ${sp}% $(( el / 60 ))m ago, + ${BG_RATE}%/h since"
  fi
  BG_EST=$(( base + BG_RATE * el / 3600 ))
  [ "$BG_EST" -gt 100 ] && BG_EST=100
  if [ "$BG_RATE" -gt 0 ]; then
    BG_EXHAUST_AT=$(( now + (100 - BG_EST) * 3600 / BG_RATE ))
    if [ -n "$BG_RESET_AT" ] && [ "$BG_EXHAUST_AT" -ge "$BG_RESET_AT" ]; then BG_EXHAUST_AT=""; fi
  fi
  return 0
}

# MAY ONE MORE WINDOW START? budget_gate PRIO WAVED -> 0 yes, 1 held with
# BG_HOLD_WHY. WAVED is 1 for a start that belongs to a wave: a resume, and
# an `at: reset` entry, both of which arrive all at once after a reset by
# their nature. Asked in this order, so a held entry names the first thing
# in its way: the cap, the wave, the session line, the checkpoint, the week.
BG_HOLD_WHY=""
budget_gate() {
  local prio="$1" waved="${2:-0}" sh thr avail burn mins left hhmm
  BG_HOLD_WHY=""
  [ "$BG_ON" = 1 ] || return 0
  hhmm=""; [ -n "$BG_RESET_AT" ] && hhmm="$(date -d "@$BG_RESET_AT" '+%H:%M' 2>/dev/null)"
  if [ "$BG_RUNNING" -ge "$BG_LANES" ]; then
    BG_HOLD_WHY="held: budget -- $BG_RUNNING windows working, the cap is $BG_LANES (WATCHDOG_BUDGET_LANES, plan $BG_PLAN); starts when one stops"
    return 1
  fi
  if [ "$waved" = 1 ] && [ "$BG_WAVED" -ge "$BG_WAVE" ]; then
    BG_HOLD_WHY="held: budget -- resuming in waves of $BG_WAVE every ${BG_WAVE_MIN}m (WATCHDOG_BUDGET_WAVE); $BG_WAVED started in the last ${BG_WAVE_MIN}m, $prio waits its turn"
    return 1
  fi
  if [ -n "$BG_EST" ]; then
    sh="$(budget_prio_shift "$prio")"
    thr=$(( BG_HOLD + sh )); [ "$thr" -gt 99 ] && thr=99
    if [ "$BG_EST" -ge "$thr" ]; then
      case "$sh" in 0) sh="" ;; -*) sh=" $sh for $prio" ;; *) sh=" +$sh for $prio" ;; esac
      BG_HOLD_WHY="held: budget -- the session is at ~${BG_EST}% ($BG_EST_SRC), at or over the $prio line of ${thr}% (WATCHDOG_BUDGET_HOLD_PCT=$BG_HOLD$sh); starts after the reset${hhmm:+ at $hhmm}"
      return 1
    fi
    # NEVER START WHAT CANNOT REACH A CHECKPOINT: the start costs START_PCT,
    # and then every window -- this one included -- burns LANE_PCT an hour.
    # If what is left runs out before the lane has had WATCHDOG_BUDGET_
    # CHECKPOINT_MIN minutes, AND before the reset refills it, the lane would
    # stop at the limit mid-step with nothing committed: a start that buys
    # nothing but the resume it then needs.
    avail=$(( 100 - BG_EST - BG_START ))
    burn=$(( (BG_RUNNING + 1) * BG_LANE_PCT ))
    left=999999
    [ -n "$BG_RESET_AT" ] && left=$(( (BG_RESET_AT - BG_NOW) / 60 ))
    if [ "$avail" -le 0 ]; then mins=0
    elif [ "$burn" -gt 0 ]; then mins=$(( avail * 60 / burn ))
    else mins=999999; fi
    if [ "$mins" -lt "$BG_CKPT" ] && [ "$mins" -lt "$left" ]; then
      BG_HOLD_WHY="held: budget -- a window started now would run out in ~${mins}m (session ~${BG_EST}%, ${burn}%/h with it), before a ${BG_CKPT}m checkpoint (WATCHDOG_BUDGET_CHECKPOINT_MIN) and before the reset${hhmm:+ at $hhmm}"
      return 1
    fi
  fi
  # A SPENT WEEK holds every class, release too: the pace below allows
  # more than 100% late in the week (14 a day plus a day in hand is 112 by
  # Friday), and a window started into a week at its limit stops on its
  # first turn. It lifts when a reading shows room (the week's reset, or a
  # manual one).
  if [ -n "$BG_WEEK" ] && [ "$BG_WEEK" -ge 100 ]; then
    BG_HOLD_WHY="held: budget -- the week is at its limit (${BG_WEEK}%); starts when a reading shows room$([ -n "$BG_WEEK_RESET_AT" ] && printf ' -- it resets %s' "$(date -d "@$BG_WEEK_RESET_AT" '+%a %H:%M' 2>/dev/null)")"
    return 1
  fi
  # THE WEEK'S PACE. Never a release lane: the week line is about not ending
  # the week early, and a release that waits for Friday is the thing the
  # budget was being saved for. p2 and ops wait as soon as the week is ahead
  # of its pace, p1 only when it is two days ahead.
  if [ -n "$BG_WEEK_EFF" ] && [ "$prio" != release ]; then
    thr="$BG_WEEK_ALLOWED"
    [ "$prio" = p1 ] && thr=$(( BG_WEEK_ALLOWED + 2 * BG_DAY ))
    if [ "$BG_WEEK_EFF" -gt "$thr" ]; then
      local spent=""
      [ "$BG_RESETS_USED" -gt 0 ] && spent=" + $BG_RESETS_USED manual reset$([ "$BG_RESETS_USED" -gt 1 ] && printf s) x 100"
      BG_HOLD_WHY="held: budget -- the week is at ${BG_WEEK_EFF}% effective (${BG_WEEK}%$spent), ahead of the $prio pace of ${thr}% (${BG_DAY}%/day, WATCHDOG_BUDGET_DAY_PCT); release lanes still start"
      return 1
    fi
  fi
  return 0
}

# A START, recorded the moment it happens: the cap and the waves count these.
budget_started() {   # budget_started KIND SLUG
  printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >> "$BUDGET_STARTS"
  BG_RUNNING=$(( ${BG_RUNNING:-0} + 1 ))
  case "$1" in wave|resume) BG_WAVED=$(( ${BG_WAVED:-0} + 1 )) ;; esac
  # Kept short: a day of starts is all anything here looks back over.
  if [ "$(grep -c '' "$BUDGET_STARTS" 2>/dev/null)" -gt 500 ]; then
    tail -n 200 "$BUDGET_STARTS" > "$BUDGET_STARTS.tmp" && mv "$BUDGET_STARTS.tmp" "$BUDGET_STARTS"
  fi
}

# WRITE THE VERDICT for the dashboard and --budget: `key <TAB> value`, one
# per line, the shape of usage.tsv. HELD and HELD_WHY come from the caller,
# which is the only one who knows what it held this time; the window counts
# come from the status table just written and the wound ledger:
#   running  working now
#   limited  stopped at a limit (limited / due), waiting for it to lift
#   queued   due, but waiting for its wave or the cap (acted = queued)
#   paused   told to checkpoint by a hard wind-down whose window has not reset
budget_publish() {
  local held="${1:-0}" why="${2:-}" counts wf="$WOUND"
  # A missing file is an awk error that would blank every count: no wound
  # ledger yet is an empty one.
  [ -f "$wf" ] || wf=/dev/null
  counts="$(awk -F'\t' -v now="$BG_NOW" '
    FILENAME == ARGV[1] { if ($2 == 2 && $3 + 0 > now) wound[$1] = 1; next }
    { if ($6 == "working") r++
      else if ($6 == "limited" || $6 == "due") l++
      if ($8 == "queued") q++
      if ($6 == "paused" || ($6 == "idle" && ($1 in wound))) p++ }
    END { printf "%d\t%d\t%d\t%d", r, l, q, p }' "$wf" "$STATUS" 2>/dev/null)"
  local r=0 l=0 q=0 p=0 prev
  [ -n "$counts" ] && IFS=$'\t' read -r r l q p <<<"$counts"
  # THE LOG GETS THE CHANGES, like the memory guard: one line when the guard
  # starts holding, one when it stops. The reason itself moves every pass (the
  # estimate climbs), so a line per entry per change would be a line a pass.
  prev="$(awk -F'\t' '$1 == "held" {print $2}' "$BUDGET_FILE" 2>/dev/null)"
  if [ "${prev:-0}" = 0 ] && [ "$held" -gt 0 ]; then
    log "budget: holding $held launch(es) -- $why"
  elif [ "${prev:-0}" -gt 0 ] 2>/dev/null && [ "$held" = 0 ]; then
    log "budget: no longer holding launches"
  fi
  prev="$(awk -F'\t' '$1 == "queued" {print $2}' "$BUDGET_FILE" 2>/dev/null)"
  if [ "${prev:-0}" = 0 ] && [ "${BG_Q_HELD:-0}" -gt 0 ]; then
    log "budget: $BG_Q_HELD resume(s) waiting -- $BG_Q_WHY"
  fi
  {
    printf 'at\t%s\n' "$BG_NOW"
    printf 'on\t%s\n' "$BUDGET"
    printf 'plan\t%s\n' "$BG_PLAN"
    printf 'plan_src\t%s\n' "$BG_PLAN_SRC"
    printf 'lanes\t%s\n' "$BG_LANES"
    printf 'hold_pct\t%s\n' "$BG_HOLD"
    printf 'wind_pct\t%s\n' "$HARD_PCT"
    printf 'lane_pct\t%s\n' "$BG_LANE_PCT"
    printf 'start_pct\t%s\n' "$BG_START"
    printf 'checkpoint_min\t%s\n' "$BG_CKPT"
    printf 'day_pct\t%s\n' "$BG_DAY"
    printf 'wave\t%s\n' "$BG_WAVE"
    printf 'wave_min\t%s\n' "$BG_WAVE_MIN"
    printf 'fresh_ctx\t%s\n' "$BG_FRESH_CTX"
    printf 'session_est\t%s\n' "$BG_EST"
    printf 'session_est_src\t%s\n' "$BG_EST_SRC"
    printf 'blind\t%s\n' "$BG_BLIND"
    # "none" when the account has no 5-hour limit (usage_no_session); the
    # dashboard's budget view, and anything that forwards this file, read it here.
    printf 'session_limit\t%s\n' "$([ "${BG_NO_SESSION:-0}" = 1 ] && echo none || echo 5h)"
    printf 'session_reset_at\t%s\n' "$BG_RESET_AT"
    printf 'rate_pct_h\t%s\n' "$BG_RATE"
    printf 'rate_src\t%s\n' "$BG_RATE_SRC"
    printf 'exhaust_at\t%s\n' "$BG_EXHAUST_AT"
    printf 'week_pct\t%s\n' "$BG_WEEK"
    printf 'week_reset_at\t%s\n' "$BG_WEEK_RESET_AT"
    printf 'manual_resets\t%s\n' "$BG_RESETS_USED"
    printf 'week_eff\t%s\n' "$BG_WEEK_EFF"
    printf 'week_allowed\t%s\n' "$BG_WEEK_ALLOWED"
    printf 'running\t%s\n' "$r"
    printf 'limited\t%s\n' "$l"
    printf 'queued\t%s\n' "$BG_Q_HELD"
    printf 'queued_why\t%s\n' "$BG_Q_WHY"
    printf 'paused\t%s\n' "$p"
    printf 'held\t%s\n' "$held"
    printf 'held_why\t%s\n' "$why"
  } > "$BUDGET_FILE.tmp" 2>/dev/null && mv "$BUDGET_FILE.tmp" "$BUDGET_FILE" 2>/dev/null
  return 0
}

# ------------------------------------------- resumes, in waves, some fresh
# A RESUME IS A START, AND AFTER A RESET THEY ALL COME AT ONCE. Every window
# that stopped at the limit is due the moment it lifts, and the pass used to
# type "continue" into each of them in the order their session files happened
# to be listed: nineteen cold resumes in one pass, each re-reading its whole
# context uncached -- the storm budget_check describes. So under the guard a
# due window is QUEUED during the scan (acted = queued) and the queue is
# served after it, in priority order, through budget_gate as a wave: at most
# WATCHDOG_BUDGET_WAVE every WATCHDOG_BUDGET_WAVE_MIN minutes, under the cap
# and the lines like any launch. What does not fit stays due and is asked
# again next pass; nothing is dropped.
#
#   rank <TAB> kind <TAB> sid <TAB> pane <TAB> key <TAB> name <TAB> ctx <TAB> cwd <TAB> prio <TAB> reset
#
# kind is `due` (it stopped at a limit) or `wound` (a hard wind-down stopped
# it); key is the PROMPTED ledger's epoch for it, exactly what the immediate
# path would have written.
BUDGET_Q=()
BG_Q_HELD=0; BG_Q_WHY=""
budget_queue() {   # budget_queue KIND SID PANE KEY NAME CTX CWD RESET
  local prio; prio="$(budget_prio_of_slug "$(lane_slug_of "$5")")"
  BUDGET_Q+=("$(budget_prio_rank "$prio")"$'\t'"$1"$'\t'"$2"$'\t'"$3"$'\t'"$4"$'\t'"$5"$'\t'"${6:-0}"$'\t'"${7:--}"$'\t'"$prio"$'\t'"${8:--}")
}

budget_resume_wave() {
  local msg="$1" rank kind sid pane key name ctx cwd prio reset fired="" how lane
  BG_Q_HELD=0; BG_Q_WHY=""
  [ ${#BUDGET_Q[@]} -gt 0 ] || return 0
  budget_check
  while IFS=$'\t' read -r -u 9 rank kind sid pane key name ctx cwd prio reset; do
    [ -n "$sid" ] || continue
    if ! budget_gate "$prio" 1; then
      BG_Q_HELD=$(( BG_Q_HELD + 1 )); [ -n "$BG_Q_WHY" ] || BG_Q_WHY="$BG_HOLD_WHY"
      continue
    fi
    lane="$(lane_slug_of "$name")"
    how=""
    # FRESH, NOT RESUMED, when the context is big and there is a handover to
    # start from: budget_fresh_resume writes the entry, and the launcher opens
    # it (at once, the gate having just said yes) and closes this window.
    if [ "${ctx:-0}" -gt "$BG_FRESH_CTX" ] && wound_lane_open "$name" \
       && budget_fresh_resume "$sid" "$pane" "$name" "$ctx" "$cwd" "$prio"; then
      how=fresh
    else
      mux_tmux send-keys -t "$pane" "$msg" 2>/dev/null
      sleep 1
      mux_tmux send-keys -t "$pane" Enter 2>/dev/null
      # The immediate path's own words for the ACTION column, so a reader of
      # status.tsv cannot tell a wave from the old path except by the log.
      how=prompted; [ "$kind" = wound ] && how=wound-resume
    fi
    printf '%s\t%s\t%s\n' "$sid" "$key" "$(date +%s)" >> "$PROMPTED"
    # A FRESH RESUME IS RESERVED, NOT RECORDED: its entry is launched by
    # check_schedules later in this pass, through the gate, and the launch
    # records the start. Recorded here as well, it would count twice and hold
    # its own launch behind itself.
    if [ "$how" = fresh ]; then
      BG_RUNNING=$(( BG_RUNNING + 1 )); BG_WAVED=$(( BG_WAVED + 1 ))
    else
      budget_started resume "$lane"
    fi
    fired+="$sid"$'\t'"$how"$'\n'
    if [ "$how" = fresh ]; then
      log "budget: $name (pane $pane, ${ctx} tokens) will resume FRESH from its handover -- $SCHEDULES/$BUDGET_FRESH_FILE ($prio, wave)${BUDGET_FRESH_RC:+; its remote control is on, so the entry says rc: on}"
    elif [ "$kind" = wound ]; then
      log "resumed ${sid:0:8} in $name (pane $pane): wound down hard for the budget window that reset at $(date -d "@$key" '+%H:%M' 2>/dev/null || printf '%s' "$key"), idle since, handover still open -- in a wave ($prio)"
    else
      log "prompted ${sid:0:8} in $name (pane $pane) after reset $reset -- in a wave ($prio)"
    fi
  done 9< <(printf '%s\n' "${BUDGET_Q[@]}" | sort -t$'\t' -s -k1,1n)
  BUDGET_Q=()
  # THE STATUS ROW SAYS WHAT HAPPENED, not "queued", for the windows that went:
  # it was written before the wave was served, and the dashboard reads it.
  if [ -n "$fired" ] && [ -f "$STATUS" ]; then
    awk -F'\t' -v OFS='\t' -v f="$fired" -v now="$(date +%s)" '
      BEGIN { n = split(f, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], p, "\t"); if (p[1] != "") h[p[1]] = p[2] } }
      ($1 in h) && $8 == "queued" { $8 = (h[$1] == "fresh" ? "fresh-resume" : h[$1]); $9 = now; if (h[$1] != "fresh") $6 = "working" }
      { print }' "$STATUS" > "$STATUS.w" && mv "$STATUS.w" "$STATUS"
  fi
  return 0
}

# A FRESH SESSION FROM THE HANDOVER, INSTEAD OF A RESUME OF A HUGE CONTEXT.
#
# MEASURED (docs/budget.md): a cold resume's first turn at 500k+ tokens costs
# 2.1% of a Max 5x window on its own, and every hour after it costs 6.7% at
# that size against 3.5% for a lane under 250k -- the context is re-read on
# every request. A lane that stopped at a limit with an open handover has
# already written down what is done and what is next; reading that is cheaper
# than reading the whole conversation that produced it. This is the entry the
# roadmap-37 orchestrator wrote by hand for its paused lanes, written here:
#
#   <slug>-resume.md   the ORIGINAL entry's header (cwd, model, effort,
#                      permission mode, template, window, parent, priority),
#                      `at:` now, `resume: fresh`, `replaces: <pane> <sid>`;
#                      body: "read your handover first", then the original
#                      brief. A window opened by hand has no entry: its
#                      model, effort and mode come from its own command line.
#
# The slug is the lane's own, so the handover, the done marker and the tree
# row stay the lane's. The launcher closes the old window once the fresh one
# is up (`replaces:`); its transcript stays on disk, and the log names the
# session for `claude --resume`.
#
# REMOTE CONTROL GOES WITH IT. Closing the old window ends its /rc, and an
# /rc the owner turned on BY HAND is in no entry: the fresh window came up
# without it (DASHBOARD_NEW_RC=off), and the owner had to log in to the
# machine to start it again (theprototype-41, 2026-10-23 01:49). So when the
# old session has remote control on, the entry says `rc: on` -- unless the
# original entry says `rc:` itself, which wins either way.
BUDGET_FRESH_FILE=""
BUDGET_FRESH_RC=""
budget_fresh_resume() {
  local sid="$1" pane="$2" name="$3" ctx="$4" cwd="$5" prio="$6"
  local lane src f="" out model="" effort="" pmode="" pid k v body
  lane="$(lane_slug_of "$name")"
  [ -n "$lane" ] && [ -d "$SCHEDULES" ] || return 1
  src="$(tree_field "$lane" 6)"
  case "$src" in *.md) [ -f "$SCHEDULES/$src" ] && f="$SCHEDULES/$src" ;; esac
  out="$SCHEDULES/$lane-resume.md"
  # One pending fresh resume per lane; an older one that already ran is a
  # record worth keeping, so a second gets the hour on its name.
  if [ -f "$out" ]; then
    [ "$(sched_field "$out" status)" = pending ] && return 1
    out="$SCHEDULES/$lane-resume-$(date +%m%d%H%M).md"
  fi
  if [ -z "$f" ]; then
    pid="$(awk -F'\t' -v p="$pane" '$5 == p {print $12; exit}' "$SNAPSHOT" 2>/dev/null)"
    [ -n "$pid" ] && IFS=$'\t' read -r model effort pmode < <(snap_flags_of_pid "$pid"; printf '\n')
  fi
  BUDGET_FRESH_RC=""
  if { [ -z "$f" ] || [ -z "$(sched_field "$f" rc)" ]; } && pane_rc_on "$sid" "$pane"; then
    BUDGET_FRESH_RC=on
  fi
  {
    printf 'type: work\n'
    printf 'at: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf 'title: %s (fresh resume)\n' "$lane"
    printf 'slug: %s\n' "$lane"
    if [ -n "$f" ]; then
      # handed-from and lane-env TOGETHER: a lane handed here with its
      # sender's lane_env must not start fresh without it (lane_env_for_launch
      # honours the header only beside handed-from). The opt-out phrase needs
      # nothing: it is in the original brief, quoted below as it was.
      for k in window parent cwd template model effort permission-mode priority rc watchdog monitor handed-from lane-env; do
        v="$(sched_field "$f" "$k")"
        [ "$k" = cwd ] && [ -z "$v" ] && v="$cwd"
        [ -n "$v" ] && printf '%s: %s\n' "$k" "$v"
      done
    else
      printf 'cwd: %s\n' "$cwd"
      [ -n "$model" ] && printf 'model: %s\n' "$model"
      [ -n "$effort" ] && printf 'effort: %s\n' "$effort"
      [ -n "$pmode" ] && printf 'permission-mode: %s\n' "$pmode"
      [ "$prio" != p1 ] && printf 'priority: %s\n' "$prio"
    fi
    [ "$BUDGET_FRESH_RC" = on ] && printf 'rc: on\n'
    printf 'resume: fresh\n'
    printf 'replaces: %s %s\n' "$pane" "$sid"
    printf 'status: pending\n'
    printf 'created: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf 'launched:\n'
    printf -- '---\n'
    printf 'You are lane {{SLUG}}, resuming in a FRESH session: the old one stopped at a usage limit with %s tokens of context, and resuming it would have re-read all of them. Read your handover {{HANDOVER}} first (questions: {{QUESTIONS}}), check `git status` and `git log` in {{CWD}}, and continue from the handover'"'"'s next step. If a "Budget checkpoint" note tells you to wind down, land the step you are on, commit, update the handover and stop.\n' "$ctx"
    if [ -n "$f" ]; then
      body="$(sched_body "$f")"
      [ -n "$body" ] && printf '\nYour original brief follows.\n\n%s\n' "$body"
    fi
  } > "$out.tmp" && mv "$out.tmp" "$out" || return 1
  BUDGET_FRESH_FILE="$(basename "$out")"
  return 0
}

# IS REMOTE CONTROL ON IN THIS SESSION? Claude Code keeps one file per
# running claude, <config>/sessions/<pid>.json, and writes `bridgeSessionId`
# into it when /rc connects and null when it disconnects (MEASURED on 2.1.309,
# 2026-10-23: the one window with /rc on had a session_... id there, the 14
# without it null). Nothing on screen says it reliably -- the footer of a
# working window does not. The pid is the pane's claude from status.tsv, and
# the file must name the same session, so a reused pid or a stale file from a
# dead claude never answers for this one.
pane_rc_on() {   # pane_rc_on SID PANE
  local sid="$1" pane="$2" pid j
  [ -n "$sid" ] && [ -n "$pane" ] || return 1
  pid="$(awk -F'\t' -v p="$pane" -v s="$sid" '$3 == p && $1 == s {print $19; exit}' "$STATUS" 2>/dev/null)"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  j="$MUX_CONFIG_DIR/sessions/$pid.json"
  [ -f "$j" ] || return 1
  grep -qE "\"sessionId\": *\"$sid\"" "$j" && grep -qE '"bridgeSessionId": *"[^"]' "$j"
}

# THE OLD WINDOW OF A FRESH RESUME, closed once the new one is up. Only if
# its pane still holds the session the entry named and that session is not
# working: a window somebody has since typed into is theirs, not ours.
budget_close_replaced() {
  local f="$1" rep opane osid wid cur st
  rep="$(sched_field "$f" replaces)"
  [ -n "$rep" ] || return 0
  opane="${rep%% *}"; osid="${rep#* }"
  cur="$(awk -F'\t' -v p="$opane" '$3 == p {print $1 "\t" $6; exit}' "$STATUS" 2>/dev/null)"
  st="${cur#*$'\t'}"; cur="${cur%%$'\t'*}"
  if [ "$cur" != "$osid" ] || [ "$st" = working ]; then
    log "schedule $(basename "$f"): left the old window (pane $opane) open -- it no longer holds ${osid:0:8} idle"
    return 0
  fi
  wid="$(mux_tmux display-message -p -t "$opane" '#{window_id}' 2>/dev/null)" || return 0
  [ -n "$wid" ] || return 0
  mux_tmux kill-window -t "$wid" 2>/dev/null && \
    log "schedule $(basename "$f"): closed the old window $wid (pane $opane); its session is on disk -- claude --resume $osid"
  return 0
}

# ------------------------------------------------------- states and tags
# ONE STATE, ANY NUMBER OF TAGS (docs/watchdog.md, "States and tags").
#
# A window's STATE is the one thing it needs or is doing, and the watchdog
# acts on it: `due` is typed into, `waiting` pages the phone, `working`
# counts toward the budget cap. That is why it stays ONE word. Everything
# that can be true AT THE SAME TIME goes in the TAGS column instead, comma
# separated: a lane can be `working` and own a dev server and hold an e2e
# slot, and `done` with a server it forgot to stop.
#
# WHY THE PROCESS TREE. MEASURED 2026-10-07 on this box: lane 38-int-a read
# `idle` while its shell ran `bash ./run-snap2.sh` (a test run), lane
# 37-int-126 read `idle` while it ran `gh run watch`, and on 2026-10-06 two
# lanes sat inside `e2e-slot ... sleep 5`, waiting for a Playwright slot,
# while the dashboard said `working`. Every one of those facts is a child
# process of the window's claude, and nothing else on the machine says it.
# An idle claude has NO children (checked across the box's twelve sessions):
# its tool shells are `/bin/bash -c source .../shell-snapshots/...`, so a
# live one is a job the turn left running, never furniture.
#
# COST. One builtin read of /proc/<pid>/stat per process per pass (~400 on
# this box, no fork), and a cmdline read only for the descendants of a claude
# and for dev-server candidates. The pass already walks /proc that way for the
# memory guard.
PROC_PPID=(); PROC_KIDS=(); PROC_START=(); PROC_CMDC=()
PROC_UP=0
# Seconds each session's e2e-slot has waited, for tag_alerts, this pass only.
declare -A TAG_WAIT=()
proc_scan() {
  local d pid st ppid
  local -a f
  PROC_PPID=(); PROC_KIDS=(); PROC_START=(); PROC_CMDC=()
  # A Mac's /proc is rebuilt here, once a pass (~0.2 s for 750 processes,
  # measured on an Apple-silicon Mac): everything after this reads it.
  [ "${MUX_OS:-Linux}" = Darwin ] && [ -z "${MUX_PROC:-}" ] && "$MUX_PYTHON" "$WD_SRC/muxproc.py" build "$PROC" 2>>"$LOG"
  read -r PROC_UP _ 2>/dev/null < "$UPTIME_FILE"; PROC_UP="${PROC_UP%%.*}"
  for d in "$PROC"/[0-9]*; do
    pid="${d#"$PROC"/}"
    read -r st 2>/dev/null < "$d/stat" || continue
    st="${st##*) }"; read -r -a f <<<"$st"
    ppid="${f[1]:-0}"
    PROC_PPID[$pid]="$ppid"; PROC_KIDS[$ppid]+=" $pid"; PROC_START[$pid]="${f[19]:-0}"
  done
}
# A process's argv joined with spaces, read once and cached for the pass.
proc_cmd() {
  local pid="$1"; local -a a
  if [ -z "${PROC_CMDC[$pid]+x}" ]; then
    mapfile -d '' -t a 2>/dev/null < "$PROC/$pid/cmdline"
    PROC_CMDC[$pid]="${a[*]}"
  fi
  printf '%s' "${PROC_CMDC[$pid]}"
}
# Seconds a process has been alive (clock ticks are 100/s on Linux).
proc_age() { printf '%s' $(( PROC_UP - ${PROC_START[$1]:-0} / 100 )); }

# THE TAGS A CLAUDE'S PROCESS TREE CARRIES. Sets W_BG (1: a tool shell is
# still running) and W_TAGS (comma separated), and W_E2E_WAIT (seconds the
# e2e-slot has waited, 0 when not waiting).
#
# A WRAPPING SHELL IS NEVER CLASSIFIED, only walked through: the tool shell's
# own argv is `bash -c "source ...; eval '<the whole command>'"`, so the text
# of every command it will run is in it, and matching that would tag a lane
# `e2e` for a command that has not started. Only the processes the shell
# actually started are read, by their own argv.
#
#   e2e        an e2e-slot holds a slot (its child is the command)
#   e2e-wait   an e2e-slot is waiting for one (its child is `sleep 5`)
#   test       a test runner: npm/pnpm/yarn test or e2e, vitest, jest,
#              pytest, playwright test, a tests/test_* script, go/cargo test
#   ci         watching GitHub: gh run watch, gh pr checks
#   sleep      a `sleep N` (N >= 20) poller outside e2e-slot
#   job:NAME   any other script or program the turn left running -- only
#              when the window is NOT working, where it is the whole answer
#              to "what is it waiting for"
TAG_TEST_RE='(^| )((npm|pnpm|yarn)( run)? (test|e2e)|npx (vitest|jest|playwright)|vitest|jest|pytest|playwright test|go test|cargo test)( |$)|(^| )python[0-9.]* -m (pytest|unittest)|/tests?/test_[^ ]*'
TAG_CI_RE='^gh (run watch|pr checks|run view)'
window_tags() {
  local pid="$1" working="$2" p c cmd base base1 kid kcmd n=0 waiting
  local -a queue argv
  local -A have=() wrap=()
  W_BG=0; W_TAGS=""; W_E2E_WAIT=0
  [ -n "$pid" ] || return 0
  for c in ${PROC_KIDS[$pid]-}; do
    case "$(proc_cmd "$c")" in *shell-snapshots/snapshot-*) W_BG=1 ;; esac
  done
  queue=(${PROC_KIDS[$pid]-})
  while [ ${#queue[@]} -gt 0 ] && [ "$n" -lt 200 ]; do
    p="${queue[0]}"; queue=("${queue[@]:1}"); n=$(( n + 1 ))
    cmd="$(proc_cmd "$p")"
    [ -n "$cmd" ] || continue
    read -r -a argv <<<"$cmd"
    base="${argv[0]##*/}"; base1="${argv[1]:-}"; base1="${base1##*/}"
    case "$base" in
      bash|sh|dash|zsh)
        if [ "${argv[1]:-}" = -c ]; then
          wrap[$p]=1; queue+=(${PROC_KIDS[$p]-}); continue
        fi ;;
    esac
    # A RECOGNISED PROCESS ENDS THE WALK DOWN ITS BRANCH: what an e2e run or
    # a test runner starts (a browser, `timeout`, the test files) is its own
    # business, and naming those would bury the one tag that says it all.
    if [ "$base" = e2e-slot ] || [ "$base1" = e2e-slot ]; then
      waiting=1
      for kid in ${PROC_KIDS[$p]-}; do
        kcmd="$(proc_cmd "$kid")"
        # `flock` is the blocked --exclusive wait, or a probe for a free slot
        # caught mid-poll: neither is a run.
        case "$kcmd" in "sleep 5"|flock*) ;; *) waiting=0 ;; esac
      done
      [ -z "${PROC_KIDS[$p]-}" ] && waiting=1
      if [ "$waiting" = 1 ]; then have[e2e-wait]=1; W_E2E_WAIT="$(proc_age "$p")"
      else have[e2e]=1; fi
      continue
    fi
    if [ "$base" = sleep ]; then
      [ "${PROC_PPID[$p]}" ] && case "$(proc_cmd "${PROC_PPID[$p]}")" in *e2e-slot*) continue ;; esac
      case "${argv[1]:-}" in ''|*[!0-9]*) ;; *) [ "${argv[1]}" -ge 20 ] && have[sleep]=1 ;; esac
      continue
    fi
    if [[ "$cmd" =~ $TAG_TEST_RE ]]; then have[test]=1; continue; fi
    if [[ "$cmd" =~ $TAG_CI_RE ]]; then have[ci]=1; continue; fi
    # Anything else is walked through, and named -- after its script (bash
    # ./run-snap2.sh) or its program -- only when a SHELL started it: that is
    # the command the turn ran, not something deep inside it. And only when
    # the window is not working, where it is the whole answer to "what is it
    # waiting for".
    if [ "$working" != 1 ] && [ -n "${wrap[${PROC_PPID[$p]:-0}]-}" ]; then
      case "$base" in
        bash|sh|node|python|python3|env) [ -n "$base1" ] && [ "${argv[1]:0:1}" != - ] && have["job:$base1"]=1 ;;
        *) have["job:$base"]=1 ;;
      esac
    fi
    queue+=(${PROC_KIDS[$p]-})
  done
  # e2e carries its test run: `test` beside it says nothing new.
  [ -n "${have[e2e]-}${have[e2e-wait]-}" ] && unset 'have[test]'
  local t
  for t in e2e e2e-wait test ci sleep; do [ -n "${have[$t]-}" ] && W_TAGS+="${W_TAGS:+,}$t"; done
  for t in "${!have[@]}"; do case "$t" in job:*) W_TAGS+="${W_TAGS:+,}$t" ;; esac; done
  return 0
}

# EVERY LANE'S PRIORITY CLASS, from the entry tree.tsv says launched it: one
# awk per pass for all of them, instead of two forks per window.
declare -A TAG_PRIO=()
tag_prio_map() {
  local slug p
  TAG_PRIO=()
  [ -f "$TREE" ] || return 0
  while IFS=$'\t' read -r slug p; do
    [ -n "$slug" ] && TAG_PRIO["$slug"]="$(budget_prio_norm "$p")"
  done < <(awk -F'\t' -v d="$SCHEDULES" '
    $6 ~ /\.md$/ { f = d "/" $6; p = ""
      while ((getline l < f) > 0) { if (l == "---") break; if (l ~ /^priority: /) p = substr(l, 11) }
      close(f); if (p != "") print $1 "\t" p }' "$TREE" 2>/dev/null)
}

# DEV SERVERS, OWNED BY WINDOW, appended to the TAGS column of the table just
# written: `serve:5380`. A server started through lane-dev is detached (its
# parent is init), so the process tree cannot say whose it is; its FOLDER
# can. A folder named after a lane's slug is that lane's; otherwise it is the
# window's whose folder is the longest prefix of the server's -- the memory
# guard's rule (mem_stop_dev), so a deeper lane wins over a parent folder. The
# port comes from the server's own argv (`--port 5380`, measured: that is how
# lane-dev and every lane on this box start vite); a server started without
# one is plain `serve`.
tag_servers() {
  local tsv="$1" d pid cmd cwd port list=""
  local -a a
  local -A seen=()
  for d in "$PROC"/[0-9]*; do
    pid="${d#"$PROC"/}"
    mapfile -d '' -t a 2>/dev/null < "$d/cmdline" || continue
    cmd="${a[*]}"
    case "$cmd" in
      *node_modules/.bin/vite*|*"vite dev"*|*"npm run dev"*|*"npm exec vite"*) ;;
      *) continue ;;
    esac
    cwd="$(readlink "$d/cwd" 2>/dev/null)" || continue
    port=""
    [[ "$cmd" =~ --port[=\ ]([0-9]+) ]] && port="${BASH_REMATCH[1]}"
    [ -z "${seen[$cwd/$port]-}" ] || continue
    seen[$cwd/$port]=1
    list+="S"$'\t'"$cwd"$'\t'"$port"$'\n'
  done
  [ -n "$list" ] || return 0
  { printf '%s' "$list"; cat "$tsv"; } | awk -F'\t' -v OFS='\t' '
    $1 == "S" { sc[++s] = $2; sp[s] = $3; next }
    { row[++n] = $0; cw[n] = $16; nm[n] = $2; gsub(/➥/, "", nm[n]) }
    END {
      for (i = 1; i <= s; i++) {
        best = 0
        # A FOLDER THAT ENDS IN THE SLUG OF A LANE BELONGS TO IT, first:
        # MEASURED, lane 38-int-a works in theprototype-lane-38-int-a and
        # its e2e runs a server from run-38-int-a -- no window folder is a
        # prefix of that one except the shared parent, which would have taken
        # it. Longest slug wins (38-int-a over int-a).
        b = sc[i]; sub(/.*\//, "", b)
        for (j = 1; j <= n; j++) {
          if (length(nm[j]) < 3 || nm[j] == "-") continue
          if (b == nm[j] || (length(b) > length(nm[j]) && substr(b, length(b) - length(nm[j])) == "-" nm[j]))
            if (!best || length(nm[j]) > length(nm[best])) best = j
        }
        # ...else the window whose folder is the longest prefix of its own.
        if (!best) for (j = 1; j <= n; j++) {
          if (cw[j] == "" || cw[j] == "-") continue
          if (sc[i] != cw[j] && index(sc[i], cw[j] "/") != 1) continue
          if (!best || length(cw[j]) > length(cw[best])) best = j
        }
        if (best) add[best] = add[best] (add[best] ? "," : "") "serve" (sp[i] != "" ? ":" sp[i] : "")
      }
      for (j = 1; j <= n; j++) {
        if (j in add) { split(row[j], f, "\t"); t = f[21]; f[21] = (t != "" && t != "-") ? t "," add[j] : add[j]
          o = f[1]; for (k = 2; k <= 21; k++) o = o "\t" f[k]; print o }
        else print row[j]
      }
    }' > "$tsv.serve" && mv "$tsv.serve" "$tsv"
}

# THE TWO TAG ALERTS (MUXTOPUS_NOTIFY_TAGS, off by default). A tag changes
# too often to page anybody by itself; these are the two combinations that
# mean somebody should act:
#   * e2e-wait for more than 30 minutes -- the slots are taken by something
#     that is not finishing, and the lane is burning its turn on a poll;
#   * done (or handed off) with a dev server still running -- the lane is
#     over and its server is holding memory and a port for nobody.
# Each is told once and "cleared" once, like every alert here.
tag_alerts() {
  local lane sid name state tags waited
  [ "$NOTIFY_READY" = 1 ] || return 0
  NOTIFY_FAM[tag]=1
  while IFS=$'\t' read -r sid name state tags; do
    waited="${TAG_WAIT[$sid]-0}"
    lane="$(lane_slug_of "$name")"
    [ -n "$lane" ] && [ "$lane" != - ] || continue
    if [[ ",$tags," == *",e2e-wait,"* ]] && [ "${waited:-0}" -ge 1800 ]; then
      notify_alert "tag:e2ewait:$lane" e2ewait "${MUXTOPUS_NOTIFY_TAGS:-off}" "e2e slot: $name waiting" \
        "waiting $(dur_hm "$waited") for an e2e slot; every slot is held by something that is not finishing"
    fi
    if { [ "$state" = done ] || [ "$state" = handed-off ]; } && [[ ",$tags," == *",serve"* ]]; then
      notify_alert "tag:doneserve:$lane" doneserve "${MUXTOPUS_NOTIFY_TAGS:-off}" "server left running: $name" \
        "$state, with a dev server still up ($(tr ',' '\n' <<<"$tags" | grep '^serve' | paste -sd' ' -)); lane-dev stop <port>"
    fi
  done < <(awk -F'\t' '{print $1 "\t" $2 "\t" $6 "\t" $21}' "$STATUS" 2>/dev/null)
}

# FREE DISK (MUXTOPUS_NOTIFY_DISK, off by default). The machine this daemon
# runs on is told once when the free space on WATCHDOG_DISK_PATH (default /)
# drops under WATCHDOG_DISK_MIN_GB (default 150) and "cleared" once it is back
# over it. Every host runs its own watchdog, so each one watches its own disk;
# the host's name (from hosts.conf, else hostname -s) is in the title.
# df -Pk reads the same on GNU and BSD.
disk_alert() {
  local path="${WATCHDOG_DISK_PATH:-/}" min="${WATCHDOG_DISK_MIN_GB:-150}" kb gb h
  [ "$NOTIFY_READY" = 1 ] || return 0
  NOTIFY_FAM[disk]=1
  kb="$(df -Pk "$path" 2>/dev/null | awk 'NR==2{print $4}')"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 0
  gb=$(( kb / 1048576 ))
  # Not alive this pass = the family's "cleared" message goes out by itself.
  [ "$gb" -lt "$min" ] 2>/dev/null || return 0
  h="${MUXTOPUS_HOST_NAME:-$(hostname -s 2>/dev/null)}"
  notify_alert "disk:low" disklow "${MUXTOPUS_NOTIFY_DISK:-off}" "disk low on ${h:-this host}" \
    "$gb GB free on $path, under the $min GB the lanes need; clear caches, old worktrees and build output"
}

# Rewrite the status (and stamp launched:) in place. Only the header is
# touched; sed stops caring after the fact because both lines sit before ---.
sched_mark() {
  local f="$1" st="$2"
  sed -i -e "s/^status: .*/status: $st/" \
         -e "s/^launched:.*/launched: $(date '+%Y-%m-%d %H:%M')/" "$f" 2>/dev/null
}

# ---------------------------------------------------------------- the tree
# One column of one row. Column 2 is the parent, 3 the window id, 4 the pane.
tree_field() {
  awk -F'\t' -v s="$1" -v c="$2" '$1==s{v=$c} END{print v}' "$TREE" 2>/dev/null
}

# Every window id tmux currently has, one per line -- asked once per caller
# rather than once per row, because this runs inside a 30s loop.
tree_live_windows() {
  mux_tmux list-windows -a -F '#{window_id}' 2>/dev/null
}

# Record a launch, replacing any earlier row for the same slug: a lane that is
# resumed is the same lane in a new window, not a second entry. Rows for
# windows that are both gone and old are dropped on the way past, which is the
# only pruning this file needs.
tree_record() {
  local slug="$1" parent="$2" wid="$3" pane="$4" f="$5" now live
  now="$(date +%s)"
  live="$(tree_live_windows | paste -sd, -)"
  if [ -f "$TREE" ]; then
    awk -F'\t' -v OFS='\t' -v s="$slug" -v now="$now" -v keep="$TREE_KEEP" \
        -v live=",$live," '
      $1==s { next }
      { if (index(live, "," $3 ",") > 0 || (now - $5) < keep) print }
    ' "$TREE" > "$TREE.tmp" 2>/dev/null
  else
    : > "$TREE.tmp"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$slug" "$parent" "$wid" "$pane" "$now" "$(basename "$f")" >> "$TREE.tmp"
  mv "$TREE.tmp" "$TREE"
}

# FILL IN A PARENT ON A ROW THAT ALREADY EXISTS. Only ever writes an EMPTY
# parent: one already recorded -- by a launch, or by a hand editing the file --
# is never overwritten, so this can run every pass without fighting anybody.
tree_set_parent() {
  local slug="$1" parent="$2"
  [ -f "$TREE" ] || return 1
  awk -F'\t' -v OFS='\t' -v s="$slug" -v p="$parent" \
      '$1==s && $2==""{$2=p} {print}' "$TREE" > "$TREE.tmp" 2>/dev/null || return 1
  mv "$TREE.tmp" "$TREE"
}

# ADOPT A WINDOW BY NAME, as a root. `window:` names the window a lane is
# launched from, and that is its parent whether or not this scheduler opened
# it: the commonest parent on this machine is v113-orchestrator, a hand-made
# orchestrator window that spawned five lanes. Requiring the scheduler to have
# opened the target left every one of those five a root, tree.tsv held nothing
# but roots, and the dashboard's fold keys had no subtree to fold -- the
# feature looked broken because the data said there was no tree.
tree_adopt_name() {
  local name="$1" row wid pane
  [ -n "$name" ] || return 1
  [ -n "$(tree_field "$name" 1)" ] && return 0
  row="$(mux_tmux list-windows -t "$MUX_TMUX" \
           -F $'#{window_name}\t#{window_id}\t#{pane_id}' 2>/dev/null \
         | awk -F'\t' -v n="$name" '$1==n{print $2 "\t" $3; exit}')"
  [ -n "$row" ] || return 1
  wid="${row%%	*}"; pane="${row##*	}"
  [ -n "$wid" ] || return 1
  tree_record "$name" "" "$wid" "$pane" "(adopted)"
}

# How deep a slug sits, counting ancestors. Bounded, so a row that somehow
# names itself as its own parent cannot hang the daemon.
tree_depth() {
  local s="$1" d=0 p
  while [ "$d" -lt 8 ]; do
    p="$(tree_field "$s" 2)"
    [ -n "$p" ] || break
    d=$(( d + 1 )); s="$p"
  done
  printf '%s' "$d"
}

# A slug and every descendant of it, one per line.
tree_family() {
  printf '%s\n' "$1"
  awk -F'\t' -v root="$1" '
    { slug[NR]=$1; par[$1]=$2 }
    END {
      for (i = 1; i <= NR; i++) {
        s = slug[i]; p = par[s]; n = 0
        while (p != "" && n < 8) {
          if (p == root) { print s; break }
          p = par[p]; n++
        }
      }
    }' "$TREE" 2>/dev/null
}

# The highest window index in a subtree, so a new child is inserted AFTER its
# siblings rather than between them. Contiguity in the flat list is most of the
# visual benefit of a tree for almost none of the code -- and it is the only
# part tmux itself can be made to honour.
subtree_last_index() {
  local root="$1" map s wid idx best=""
  map="$(mux_tmux list-windows -t "$MUX_TMUX" -F '#{window_id} #{window_index}' 2>/dev/null)"
  [ -n "$map" ] || return 0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    wid="$(tree_field "$s" 3)"
    [ -n "$wid" ] || continue
    idx="$(awk -v w="$wid" '$1==w{print $2; exit}' <<<"$map")"
    [ -n "$idx" ] || continue
    if [ -z "$best" ] || [ "$idx" -gt "$best" ]; then best="$idx"; fi
  done < <(tree_family "$root")
  printf '%s' "$best"
}

# ADOPT WINDOWS THE TREE DOES NOT KNOW. A ➥ window can predate this file, be
# renamed by hand, or belong to a lane resumed some other way -- and a tree that
# only knows what it opened itself would draw half a session. An adopted window
# is a ROOT: its parentage is genuinely unknown, and inventing one would be
# worse than saying so.
# IS THIS WINDOW A LANE? The question the ➥ prefix used to answer.
#
# THE ARROW WAS A CACHE, written into the display name, of something already
# recorded elsewhere -- and the window name is the worst place to keep it,
# because it is the one field a person can edit. So the test is now positive
# evidence, cheapest first:
#
#   1. the tree already knows this window or pane -- the normal case, written
#      by tree_record the moment the launcher opens a lane;
#   2. a schedule entry names the slug (its own, or a resume of it);
#   3. HANDOVERS/STATUS-<slug>.md exists -- a lane that wrote a handover is a
#      lane by the only definition that matters.
#
# THE INVARIANT THIS PROTECTS, and the reason it is a whitelist and never
# "any window": A WINDOW OPENED BY HAND, WITH NO CLAUDE IN IT, IS NOT A LANE
# AND MUST NOT BECOME ONE. `status`, `claude`, a `bash` window, a scratch
# window named after whatever you were doing -- none of them can pass any of
# the three tests above, which is exactly the behaviour to keep.
tree_is_lane() {
  local slug="$1" wid="$2" pane="$3"
  [ -n "$slug" ] || return 1
  if [ -n "$wid" ] || [ -n "$pane" ]; then
    awk -F'\t' -v w="$wid" -v p="$pane" \
      '($3!="" && $3==w) || ($4!="" && $4==p) { f=1 } END { exit !f }' \
      "$TREE" 2>/dev/null && return 0
  fi
  sched_names_slug "$slug" && return 0
  [ -f "$HANDOVERS/STATUS-$slug.md" ] && return 0
  return 1
}

# ADOPT WINDOWS THE TREE DOES NOT KNOW. A lane's window can predate this file,
# be renamed by hand, or belong to a lane resumed some other way -- and a tree
# that only knows what it opened itself would draw half a session. An adopted
# window is a ROOT: its parentage is genuinely unknown, and inventing one would
# be worse than saying so.
tree_adopt() {
  local wid name pane slug known
  mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null || return 0
  while IFS=$'\t' read -r wid name pane; do
    known="$(awk -F'\t' -v w="$wid" '$3==w{f=1} END{print f}' "$TREE" 2>/dev/null)"
    [ -n "$known" ] && continue
    # Old windows still carry the markers; lane_slug_of strips them.
    slug="$(lane_slug_of "$name")"
    tree_is_lane "$slug" "$wid" "$pane" || continue
    tree_record "$slug" "" "$wid" "$pane" "(adopted)"
  done < <(mux_tmux list-windows -t "$MUX_TMUX" \
             -F $'#{window_id}\t#{window_name}\t#{pane_id}' 2>/dev/null)
  return 0
}

# TAKE THE ➥ MARKERS OFF THE WINDOWS THAT ALREADY HAVE THEM. Once, ever.
#
# Lanes are named for their slug now (tree_wname). Without this, every window
# opened by an older release keeps its arrows for the rest of its life, so a
# session reads as half-migrated forever and two lanes opened a day apart look
# like different kinds of thing.
#
# CAREFUL, BECAUSE IT RENAMES WINDOWS IN A LIVE SESSION:
#   * only windows whose name actually starts with a marker are touched;
#   * only if tree_is_lane agrees -- a hand-made window someone happened to
#     name with an arrow is not a lane and is left alone;
#   * never onto a name another window already has, which would make two
#     windows indistinguishable and break every lookup by name;
#   * the tree is re-keyed in the same pass, so tree.tsv and tmux agree;
#   * every rename is logged, and the whole thing is skipped after the first
#     successful run (NAMES_MIGRATED).
#
# --migrate-names --dry-run prints what it would do and changes nothing.
migrate_window_names() {
  local dry="${1:-}" wid name pane slug taken n=0
  mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null || return 0
  taken="$(mux_tmux list-windows -t "$MUX_TMUX" -F $'#{window_name}' 2>/dev/null \
           | paste -sd$'\n' -)"
  while IFS=$'\t' read -r wid name pane; do
    case "$name" in ➥*) ;; *) continue ;; esac
    slug="$(lane_slug_of "$name")"
    [ -n "$slug" ] || continue
    if ! tree_is_lane "$slug" "$wid" "$pane"; then
      log "migrate-names: $name is not a lane (no tree row, entry or handover); left alone"
      continue
    fi
    if printf '%s\n' "$taken" | grep -qxF "$slug"; then
      log "migrate-names: $name -> $slug REFUSED, a window is already called $slug"
      continue
    fi
    if [ "$dry" = dry ]; then
      echo "would rename $name -> $slug (win $wid)"
    else
      mux_tmux rename-window -t "$wid" "$slug" 2>/dev/null || continue
      tree_record "$slug" "$(tree_field "$slug" 2)" "$wid" "$pane" "(renamed)"
      log "migrate-names: $name -> $slug (win $wid)"
    fi
    taken="$taken"$'\n'"$slug"
    n=$(( n + 1 ))
  done < <(mux_tmux list-windows -t "$MUX_TMUX" \
             -F $'#{window_id}\t#{window_name}\t#{pane_id}' 2>/dev/null)
  [ "$dry" = dry ] || [ "$n" = 0 ] || log "migrate-names: $n window(s) renamed"
  return 0
}

# The tree as text, for --tree and for a reader with no dashboard.
tree_print() {
  local live; live="$(tree_live_windows | paste -sd, -)"
  awk -F'\t' -v live=",$live," '
    { par[$1]=$2; wid[$1]=$3; pane[$1]=$4; at[$1]=$5; src[$1]=$6; order[++n]=$1 }
    function draw(s, depth,   i, pad) {
      pad = ""
      for (i = 0; i < depth; i++) pad = pad "  "
      # ASCII, deliberately: gawk escapes non-ASCII bytes in a POSIX locale,
      # and this daemon must NOT set a UTF-8 one -- the tr -c in
      # sched_sanitise counts BYTES, so a locale change would silently
      # change every slug. (An apostrophe here would end this awk program.)
      printf "%s%s%s\t%s\t%s\t%s\n", pad, (depth ? "+- " : ""), s, wid[s],
             (index(live, "," wid[s] ",") > 0 ? "open" : "closed"),
             strftime("%m-%d %H:%M", at[s])
      for (i = 1; i <= n; i++) if (par[order[i]] == s) draw(order[i], depth + 1)
    }
    END { for (i = 1; i <= n; i++) if (par[order[i]] == "" ) draw(order[i], 0) }
  ' "$TREE" 2>/dev/null
}

# THE PARENT OF A NEW WINDOW, as a slug.
#
# An explicit `parent:` wins -- that is how a hand says it, and how the
# dashboard records it when one window schedules another. Otherwise it is
# DERIVED from `window:`: the target a new window is inserted after is, in
# practice, the window it was launched from, and taking it as the parent is
# what makes the tree fill itself in without anyone maintaining it.
#
# ANY LIVE WINDOW COUNTS, not only one this scheduler opened. That earlier
# restriction meant `window: v113-orchestrator` -- an orchestrator opened by
# hand, which is how every lane on this machine was actually launched -- left
# the lane a root, and a tree whose every node is a root is a flat list. The
# named window is adopted as a root on the way past, so the child has something
# to hang from. A window that is not there at all still yields no parent.
sched_parent() {
  local f="$1" p win
  p="$(sched_field "$f" parent)"
  if [ -n "$p" ]; then sched_sanitise "$p"; return 0; fi
  win="$(sched_field "$f" window)"
  win="${win//➥/}"
  [ -n "$win" ] || return 0
  [ -n "$(tree_field "$win" 1)" ] || tree_adopt_name "$win" >/dev/null 2>&1
  [ -n "$(tree_field "$win" 1)" ] && printf '%s' "$win"
  return 0
}

# RE-ASK THE SCHEDULE FILES WHO THE PARENTS ARE, once a pass.
#
# tree_adopt records a window it finds in tmux as a root, because a bare sweep
# of tmux cannot know parentage -- and a lane launched before its parent was
# adoptable was recorded as a root too. Either way the row is then "known" and
# nothing ever revisits it, so a stranding is permanent. This re-derives the
# parent from the entry that launched the lane and fills it in, and only when
# the row's parent is still empty.
tree_reparent() {
  local f slug parent
  [ -d "$SCHEDULES" ] || return 0
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    case "$f" in */README.md) continue ;; esac
    slug="$(sched_slug "$f")"
    [ -n "$slug" ] || continue
    [ -n "$(tree_field "$slug" 1)" ] || continue   # not a window we know
    [ -n "$(tree_field "$slug" 2)" ] && continue   # already has a parent
    parent="$(sched_parent "$f")"
    [ -n "$parent" ] || continue
    [ "$parent" = "$slug" ] && continue            # self-parenting is a cycle
    tree_set_parent "$slug" "$parent" \
      && log "tree: $slug adopted under $parent (from $(basename "$f"))"
  done
  return 0
}

# The window name for a slug. THE SLUG, AND NOTHING ELSE.
#
# It used to be `➥slug`, with a second arrow for a child and a third below
# that, so the name carried both "this is a lane" and how deep it sat. Both
# have better homes and always did:
#
#   * "is this a lane" is tree.tsv plus the schedules and handovers on disk
#     (tree_is_lane) -- evidence that cannot be edited by renaming a window;
#   * the DEPTH is tree.tsv's parent column, which is what `t` on the
#     dashboard has always drawn the indented tree from. The arrows were a
#     second copy of it, visible in tmux and read by nothing.
#
# And they cost something real: `➥➥cart-api` is three columns of a narrow tmux
# status bar spent on punctuation, and the window a person could not type the
# name of. `depth` is still taken so every caller reads the same, and so the
# argument does not have to be unpicked from six call sites.
tree_wname() {
  local slug="$1"
  printf '%s' "$slug"
}

# `effort:` PINS THE REASONING EFFORT of the window's session -- the same knob
# as `effortLevel` in settings.json, handed to `claude --effort` at launch.
#
# THE LIST IS WHAT THE INSTALLED CLI ACCEPTS, read from `claude --help` on this
# machine (2.1.x: low, medium, high, xhigh, max), not what the plan guessed. An
# unknown value is DROPPED with a log line rather than passed through, because
# claude exits on an invalid --effort and the window would then never reach a
# prompt: the entry would be marked error for a typo in an optional field.
# Absent means no flag at all, which is the account default.
SCHED_EFFORTS="low medium high xhigh max"
sched_effort_ok() {
  case " $SCHED_EFFORTS " in *" $1 "*) return 0 ;; esac
  return 1
}

# `permission-mode:` PINS THE PERMISSION MODE of the window's session.
#
# WHY IT HAS TO BE AT LAUNCH. A scheduled window is unattended by definition,
# but the launcher passed no mode, so it inherited `defaultMode` from
# settings.json -- `auto` on this machine -- and an auto-mode window that meets
# a decision it will not take on its own simply STOPS, silently, which is
# exactly how four lanes sat idle for 3 days (MEASURED 2026-09-16). It cannot
# be fixed afterwards either: shift+tab cycles auto -> manual -> accept edits ->
# plan -> auto, and bypassPermissions is NOT in that cycle (pressed four times
# on a live lane to check). Launch is the only way in.
#
# THE LIST IS WHAT THE INSTALLED CLI ACCEPTS, read from `claude --help` on this
# machine, not guessed. Unknown is DROPPED with a log line, like effort: claude
# exits on an invalid --permission-mode and the window would never reach a
# prompt. Absent means no flag at all -- the account's own setting, unchanged.
#
# CASE IS FOLDED, deliberately: these are the only camelCase values in an
# otherwise all-lowercase header format, and `bypasspermissions` dropped for
# its spelling would relaunch the very failure this field exists to prevent --
# a window that stops and nobody notices. The canonical spelling is what is
# passed, and the fold is logged so the file can be corrected.
SCHED_PERM_MODES="acceptEdits auto bypassPermissions manual dontAsk plan"
# Echoes the canonical spelling of $1 and returns 0, or returns 1.
sched_perm_canon() {
  local want m
  want="$(printf '%s' "$1" | tr 'A-Z' 'a-z')"
  for m in $SCHED_PERM_MODES; do
    if [ "$(printf '%s' "$m" | tr 'A-Z' 'a-z')" = "$want" ]; then printf '%s' "$m"; return 0; fi
  done
  return 1
}

# THE SUBSTITUTABLE PART OF THE PASTE, exactly as written and before any
# placeholder is resolved: the template, the body, and the work footer. Split out from sched_compose because two things need it -- the
# composer, which substitutes over it, and the placeholder report, which has to
# see what was WRITTEN rather than what came out.
#
# The footer is itself written in placeholders. It says the same bytes it
# always did, but it now says them through the same table the body uses, so
# there is one definition of "the handover file" rather than two.
# The template file an entry names, on stdout, if it names one that exists.
# One test, used by the composer, the empty-prompt rule and --check, so the
# three cannot disagree about whether a template goes into the paste.
sched_template_file() {
  local tmpl
  tmpl="$(sched_field "$1" template)"
  [ -n "$tmpl" ] && [ -f "$SCHEDULES/templates/$tmpl.md" ] || return 1
  printf '%s' "$SCHEDULES/templates/$tmpl.md"
}

# Does a work entry have anything to paste? Its body, or -- since a work entry
# may name a template -- the template alone. An entry whose body is empty
# because the template carries the whole brief is the shape a
# self-rescheduling sweep writes, and skipping it as "empty" would end the
# chain on its second link.
sched_has_prompt() {
  [ -n "$(sched_body "$1")" ] || sched_template_file "$1" >/dev/null
}

sched_raw() {
  local f="$1" footer="${2:-1}" type tfile
  type="$(sched_field "$f" type)"
  # ANY TYPE, not only plan. It used to be plan-only, which made a work entry
  # that wanted a shared brief carry a copy of it: a self-rescheduling sweep
  # wrote its next entry with the whole 60-line template pasted into the body,
  # so an edit to the template never reached a chain already in flight. Now a
  # work entry names the template and the body is only what is particular to
  # this run; the footer still comes last, after both.
  if tfile="$(sched_template_file "$f")"; then
    cat "$tfile"
    echo
  fi
  sched_body "$f"
  if [ "$type" = work ] && [ "$footer" = 1 ]; then
    # ~ when it is under HOME, so the sentence reads as it always has here.
    local hsh="$WD_SRC/handover.sh"
    case "$hsh" in "$HOME"/*) hsh="~/${hsh#"$HOME"/}" ;; esac
    echo
    echo "Work in phases, one commit per phase. When done -- or when asked to stop -- write {{HANDOVER}} saying what is done, what is next, and anything half-finished. When the whole item is finished, run: $hsh done {{SLUG}}"
  fi
}

# THE PLACEHOLDER TABLE. Every name this scheduler resolves, and nothing else.
#
# The values are only knowable at PASTE time: a sentence written into an entry
# (or into a template shared by twenty of them) cannot name the slug, because
# the slug does not exist until the entry does. So the body carries {{SLUG}}
# and this resolves it the moment the window opens -- which is also why the
# substitution lives in the composer and not in whatever wrote the file.
#
# Pattern quoted, replacement not: quoting the pattern is what stops bash
# treating a placeholder as a glob, and the replacements are paths that must go
# in verbatim.
#
# {{HANDOVERS}} and {{STATE}} are the two folders an orchestrating window
# reads, not writes: every lane's handover, and the watchdog's own tables
# (status.tsv, repos.tsv, tree.tsv, sched-why.tsv). Without them a template
# shared by every account had to spell ~/.code/handovers, which is the wrong
# folder on any account whose MUXTOPUS_HOME is elsewhere.
#
# {{HANDOVER}} BEFORE OR AFTER {{HANDOVERS}} IS THE SAME: the pattern is the
# whole token, closing braces included, and "{{HANDOVER}}" is not a substring
# of "{{HANDOVERS}}" -- the S comes before the braces. tests/test_sched_template.sh
# resolves both in one body rather than trust that.
SCHED_PLACEHOLDERS="SLUG WINDOW HANDOVER HANDOVERS QUESTIONS SCHEDULES STATE CWD PARENT"
sched_subst() {
  local txt="$1" slug="$2" wname="$3" cwd="$4" parent="$5"
  txt="${txt//"{{SLUG}}"/$slug}"
  txt="${txt//"{{WINDOW}}"/$wname}"
  txt="${txt//"{{HANDOVER}}"/$HANDOVERS/STATUS-$slug.md}"
  txt="${txt//"{{HANDOVERS}}"/$HANDOVERS}"
  txt="${txt//"{{QUESTIONS}}"/$HANDOVERS/QUESTIONS-$slug.md}"
  txt="${txt//"{{SCHEDULES}}"/$SCHEDULES}"
  txt="${txt//"{{STATE}}"/$STATE_DIR}"
  txt="${txt//"{{CWD}}"/$cwd}"
  txt="${txt//"{{PARENT}}"/$parent}"
  printf '%s' "$txt"
}

# Every {{NAME}} a HUMAN wrote into an entry, one per line, deduplicated. The
# footer is left out on purpose: its two placeholders are this scheduler's own
# and would otherwise be reported on every work item as if the author had
# chosen them.
sched_placeholders() {
  sched_raw "$1" 0 | grep -o '{{[A-Za-z0-9_]\{1,\}}}' 2>/dev/null | sort -u
}

# Empty when every placeholder in the entry is one of the above; otherwise the
# sentence that says which are not.
#
# AN UNKNOWN PLACEHOLDER IS LEFT ALONE, never blanked: a body that meant to say
# {{PORT}} literally still says it, and one that meant a real substitution gets
# a warning instead of a silently empty sentence. Same rule as the slug -- said
# out loud in the log, in --check and on the dashboard row, rather than
# rediscovered by reading a pane.
sched_placeholder_warn() {
  local f="$1" p unknown=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case " $SCHED_PLACEHOLDERS " in *" ${p:2:${#p}-4} "*) continue ;; esac
    unknown="$unknown $p"
  done < <(sched_placeholders "$f")
  [ -n "$unknown" ] || return 0
  printf 'the body contains%s, which this scheduler does not resolve -- it is pasted as literal text (the table is: %s)' \
    "$unknown" "$(printf '{{%s}} ' $SCHED_PLACEHOLDERS | sed 's/ $//')"
}

# THE WINDOW'S IDENTITY, on stdout: which window it is, its slug, its handover
# file, and the one tmux fact a lane keeps getting wrong. This is what a
# window needs to know about itself from its first turn, and it goes into the
# SESSION'S SYSTEM PROMPT (`claude --append-system-prompt-file`), not into the
# paste.
#
# WHY NOT THE PASTE ANY MORE. It used to be the first seven lines of the body,
# pressed Enter after -- so a window opened from the dashboard with an EMPTY
# first prompt still received a paste, and spent its first turn answering a
# header: measured on this machine, the model read "its handover file is X",
# went to read X, and reported that it did not exist. The form's own row said
# "the window opens on a blank claude" and it did not. In the system prompt
# the identity costs no turn, is there for the whole session, and a brief
# that names another slug is contradicting the system prompt rather than an
# earlier user message, which is the right footing for "this one wins".
#
# NOT SUBSTITUTED: built from the resolved values out here, so a {{SLUG}} in
# it would be a placeholder resolving to the thing it was printed from.
sched_identity() {
  local slug="$1" wname="$2"
  echo "[muxtopus] This tmux window is $wname. Its lane slug is: $slug"
  echo "[muxtopus] Its handover file is: $HANDOVERS/STATUS-$slug.md"
  echo "[muxtopus] Use that slug verbatim with handover.sh (path/write/done). If a brief"
  echo "[muxtopus] names a different one, THIS one wins -- a second handover file is not"
  echo "[muxtopus] watched by anything."
  echo "[muxtopus] Inside this window \$TMUX overrides TMUX_TMPDIR: a sandboxed tmux needs -S/-L or"
  echo "[muxtopus] env -u TMUX, and a bare 'tmux kill-server' kills THIS server."
}

# WHERE THE IDENTITY FILE LIVES: one per slug, under this account's state,
# rewritten at every launch and restore. claude reads it once at startup, so
# it is not scratch -- a restore months later still finds the same path in
# the saved command line and the same words in it.
sched_identity_file() {   # sched_identity_file SLUG WNAME -> prints the path
  local slug="$1" wname="$2" d="$STATE_DIR/identity"
  mkdir -p "$d"
  sched_identity "$slug" "$wname" > "$d/$slug.md"
  printf '%s' "$d/$slug.md"
}

# DOES THE INSTALLED claude TAKE --append-system-prompt-file? Read from
# `claude --help` once per daemon process, like the effort and permission
# lists, and never guessed: a flag an older CLI rejects would have the window
# exit before its prompt, and the entry marked error for a feature it never
# asked for. Without the flag the identity is PASTED at the top of the body
# as it always was -- the old shape, with the old cost, said once in the log.
# The 10 s cap is for a claude that is not claude (a stub in a sandbox that
# reads stdin forever), so a launch can never hang on the probe.
CLAUDE_IDENTITY_FLAG=""   # "file" once probed and present, "paste" otherwise
CLAUDE_SETTINGS_FLAG=""   # "yes" once probed and present, "no" otherwise
# ONE --help, BOTH ANSWERS: the banner below needs --settings, and asking the
# CLI twice for the same page would double the probe for nothing.
claude_probe_flags() {
  [ -n "$CLAUDE_IDENTITY_FLAG" ] && return 0
  local help
  help="$(timeout 10 "$HOME/.local/bin/claude" --help 2>/dev/null)"
  if grep -q -- '--append-system-prompt-file' <<<"$help"; then
    CLAUDE_IDENTITY_FLAG=file
  else
    CLAUDE_IDENTITY_FLAG=paste
    log "claude --help does not list --append-system-prompt-file: the identity lines go at the top of the paste instead"
  fi
  if grep -q -- '--settings' <<<"$help"; then
    CLAUDE_SETTINGS_FLAG=yes
  else
    CLAUDE_SETTINGS_FLAG=no
    log "claude --help does not list --settings: a new window will not show its identity on screen (the system prompt still carries it)"
  fi
}

# THE IDENTITY, ON SCREEN AS WELL. Moving the identity into the system prompt
# (sched_identity, above) cost the user something the changelog did not say:
# the seven [muxtopus] lines used to be the top of the first message, so the
# window SAID which lane it was, and now nothing in it does. A `c` with no
# first prompt opens on a claude that is blank to the eye, and a lane's brief
# arrives as "[Pasted text #1 +170 lines]" -- expanded once it is sent, then
# scrolled away for good on a fullscreen TUI (`"tui": "fullscreen"` puts claude
# on tmux's alternate screen, where there is no scrollback at all).
#
# PUTTING THEM BACK INTO THE PASTE WOULD UNDO THE FIX: an empty plan would get
# a first message again and spend a turn answering it. So they are shown the
# way Claude Code shows a hook's message to the USER and not to the model: a
# SessionStart hook whose JSON carries `systemMessage`, handed to this one
# session with `--settings <file>`. It draws under the banner as
#
#   ⎿  SessionStart:startup says: [muxtopus] This tmux window is ...
#
# before the first prompt, costs no turn, and -- SessionStart's documented
# sources -- comes back on /clear, on a compaction and on a --resume (the
# restore), which are exactly the moments a reader wonders which window this
# is. Measured with Claude Code 2.1.286 (on startup):
# the hook runs and draws; a --settings hook is ADDED to the hooks from the
# other settings files rather than replacing them (a SessionStart hook in the
# project's settings.local.json still ran beside it), so the account's own
# PostToolUse wind-down hook is untouched; and output that is not valid JSON
# is drawn as a "hook error", which is why the message is encoded here and the
# hook only cats it.
#
# BELOW THE IDENTITY, ONE LINE SAYING WHAT THE FIRST PROMPT WILL BE: its first
# line and length, or that there is none. The window is now on screen while
# claude starts (`c` follows it at once), so the user sees the banner before
# the paste lands and should not have to guess whether one is coming.
#
# WHAT IT CANNOT DO: a CLI without --settings gets no banner (said once in the
# log, claude_probe_flags); the system prompt still carries the identity, so
# the model loses nothing.
json_str() {   # json_str TEXT -> a JSON string literal on stdout
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/}"
  printf '"%s"' "$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')"
}
# sched_banner_settings SLUG WNAME FIRST -> prints the --settings file path.
# FIRST is the "first prompt" line, already worded by the caller.
sched_banner_settings() {
  local slug="$1" wname="$2" first="$3" d="$STATE_DIR/identity" msg cmd q
  mkdir -p "$d"
  msg="$(sched_identity "$slug" "$wname")"
  [ -n "$first" ] && msg="$msg"$'\n'"[muxtopus] $first"
  printf '{"systemMessage": %s}\n' "$(json_str "$msg")" > "$d/$slug.banner.json"
  # Single-quoted for the hook's shell; a quote in the path closes and
  # reopens. `exit 0` so a file swept away months before a restore draws
  # nothing rather than a hook error.
  q="$d/$slug.banner.json"; q="'${q//\'/\'\\\'\'}'"
  cmd="cat $q 2>/dev/null; exit 0"
  printf '{"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": %s}]}]}}\n' \
    "$(json_str "$cmd")" > "$d/$slug.settings.json"
  printf '%s' "$d/$slug.settings.json"
}
# The FIRST line for a body file: its first non-blank line, cut at 100
# characters, and how long it is -- or that nothing will be pasted.
sched_first_line() {
  local bodyf="$1" first n
  if ! grep -q '[^[:space:]]' "$bodyf" 2>/dev/null; then
    printf 'No first prompt: this window opens at a blank prompt.'; return 0
  fi
  first="$(grep -m1 '[^[:space:]]' "$bodyf")"
  first="${first#"${first%%[![:space:]]*}"}"
  [ ${#first} -gt 100 ] && first="${first:0:99}…"
  n="$(grep -c '' "$bodyf")"
  printf 'First prompt (%s lines, pasted once claude is ready): %s' "$n" "$first"
}

# EXACTLY WHAT GETS PASTED, on stdout. One function, so --check reports the
# real thing rather than a description of it that can drift from it.
#
# A plan leads with its template (the contracts live there); a work item is
# followed by the checkpoint footer so every scheduled window is resumable by
# construction. The identity is NOT here any more (sched_identity); an empty
# plan therefore composes to nothing, and nothing is what gets pasted.
sched_compose() {
  local f="$1" slug="$2" wname="$3" parent="${4-}" rest
  [ $# -ge 4 ] || parent="$(sched_parent "$f")"
  # The X sentinel keeps the trailing newlines a command substitution would
  # otherwise eat, so the paste is byte-identical to what the files hold.
  rest="$( sched_raw "$f"; printf X )"
  rest="${rest%X}"
  sched_subst "$rest" "$slug" "$wname" "$(sched_field "$f" cwd)" "$parent"
}

# Open the window, get claude to a prompt, paste the body, press Enter.
# `watchdog: off` / `monitor: off`: the only value that means anything is
# `off`, in any case. Anything else, or no line at all, is the default: covered.
sched_off() {
  local v; v="$(sched_field "$1" "$2")"
  [ "${v,,}" = off ]
}

# `rc: on|off` -- SEND /rc TO THE NEW WINDOW once it is ready. Unlike the
# two opt-outs both values mean something, because there is a DEFAULT to
# override: DASHBOARD_NEW_RC (Settings, off unless set), which is how every
# new window gets it without an entry saying so. Prints "on" or "off", a tab,
# and where that came from -- the launcher uses the first half, --check
# prints both.
sched_rc() {
  local v d; v="$(sched_field "$1" rc)"; v="${v,,}"
  case "$v" in
    on|off) printf '%s\trc: %s in the entry' "$v" "$v"; return 0 ;;
  esac
  d="${DASHBOARD_NEW_RC:-off}"; d="${d,,}"
  [ "$d" = on ] || d=off
  if [ -n "$v" ]; then
    printf '%s\trc: "%s" is not on or off -- the default applies (DASHBOARD_NEW_RC=%s)' "$d" "$v" "$d"
  elif [ "$d" = on ]; then
    printf 'on\tthe Settings default, DASHBOARD_NEW_RC=on'
  else
    printf 'off\tthe default (DASHBOARD_NEW_RC=off)'
  fi
}

# SEND /rc AND GET OUT OF ITS WAY. Before the paste, never after it: once the
# body is in, the window is working, and a /rc typed then is queued as a
# MESSAGE to the model rather than run as a command. Typed literally (-l), one
# Enter, and then a short look: if what /rc drew is a dialog or a panel that
# holds the keyboard, Escape closes it -- the paste must land in the prompt,
# not in an overlay. Remote control, once on, survives its panel closing.
sched_send_rc() {
  local pane="$1" f="$2" i txt
  mux_tmux send-keys -t "$pane" -l "/rc" 2>/dev/null
  sleep 0.5
  mux_tmux send-keys -t "$pane" Enter 2>/dev/null
  for i in 1 2 3 4 5 6; do
    sleep 0.5
    txt="$(mux_tmux capture-pane -p -t "$pane" 2>/dev/null || true)"
    if prompt_scan "$txt" || grep -qiE 'esc to (close|cancel|exit|go back)|enter to (confirm|continue)' <<<"$txt"; then
      mux_tmux send-keys -t "$pane" Escape 2>/dev/null
      sleep 0.5
      log "schedule $(basename "$f"): /rc left a dialog or panel up in $pane; closed it with Escape before the paste"
      break
    fi
  done
  log "schedule $(basename "$f"): sent /rc to $pane"
}

# ------------------------------------------------------------ the recipe
# GETTING A WINDOW TO A PROMPT AND HANDING IT TEXT, in one place. The
# scheduler's launcher and the restore both open a window running claude and
# then need exactly this; two copies would drift the moment the TUI changes
# what it draws.
#
# pane_ready PANE [TRIES]: 0 once ❯ is on screen, polling every half second
# for TRIES (60: thirty seconds). The TRUST DIALOG is answered once on the
# way -- trust is per exact path in ~/.claude.json and none of the lane
# worktrees carry it, so the dialog is the common case, not an edge.
# PANE_TRUSTED is left set when it was.
#
# THE BYPASS WARNING IS NOT ANSWERED, and is never mistaken for a prompt. A
# claude started with --permission-mode bypassPermissions on a machine that
# has not accepted that mode yet (no skipDangerousModePermissionPrompt in
# ~/.claude/settings.json -- a new lane host, typically) first draws a
# warning whose menu cursor is the same ❯ as the prompt's, sitting on
# `No, exit`. Taken for a prompt, the body was pasted into it and its Enter
# quit claude: the window vanished and the entry read `launched`. Accepting
# it is the owner's call, once per machine, so this returns 2 with
# PANE_BYPASS_ASK set and leaves the window on the warning for a person.
#
# NOR IS CLAUDE'S FIRST-RUN SETUP (PANE_ONBOARD, also 2). A Claude Code that
# was signed in without ever being run at a terminal -- a token in the
# environment, on a new lane host -- opens on its welcome screens (the text
# style, the security notes, "Press Enter to continue"), and their menus draw
# the same ❯. FOUND on the first Mac lane: the body was pasted into them, the
# Enter only turned a page, and the entry read `launched` with nothing sent.
pane_ready() {
  local pane="$1" tries="${2:-60}" i txt
  PANE_TRUSTED="" PANE_BYPASS_ASK="" PANE_ONBOARD=""
  for i in $(seq 1 "$tries"); do
    sleep 0.5
    txt="$(mux_tmux capture-pane -p -t "$pane" 2>/dev/null || true)"
    if grep -q "Bypass Permissions mode" <<<"$txt" && grep -q "Yes, I accept" <<<"$txt"; then
      PANE_BYPASS_ASK=1
      return 2
    fi
    if grep -qE "Press Enter to continue|Choose the text style" <<<"$txt"; then
      PANE_ONBOARD=1
      return 2
    fi
    if [ -z "$PANE_TRUSTED" ] && grep -q "trust this folder" <<<"$txt"; then
      PANE_TRUSTED=1
      mux_tmux send-keys -t "$pane" Down 2>/dev/null; sleep 0.4
      mux_tmux send-keys -t "$pane" Enter 2>/dev/null; sleep 1
      continue
    fi
    grep -q '❯' <<<"$txt" && return 0
  done
  return 1
}

# pane_paste PANE FILE: PASTE, never send-keys -- a multi-line body through
# send-keys submits at every newline. Bracketed paste (-p) hands the TUI one
# paste event; one Enter sends it.
pane_paste() {
  local pane="$1" f="$2"
  mux_tmux load-buffer -b schedbody "$f" 2>/dev/null
  mux_tmux paste-buffer -d -b schedbody -p -t "$pane" 2>/dev/null
  sleep 1
  mux_tmux send-keys -t "$pane" Enter 2>/dev/null
}

# THE SESSION ID BEHIND A PANE WE JUST OPENED. The opt-out files are keyed by
# session id, and that id does not exist until claude mints it at startup and
# publishes it in sessions/<pid>.json, whose .tmux ends in the pane id. So an
# entry cannot carry one; the launcher looks it up once the prompt is up. It is
# normally there already by then -- the poll is for a slow first write.
sched_pane_sid() {
  local pane="$1" i f t sid
  for i in $(seq 1 10); do
    for f in "$MUX_CONFIG_DIR"/sessions/*.json; do
      [ -f "$f" ] || continue
      t="$(mux_json -r '.tmux // empty' "$f" 2>/dev/null)"
      [ "${t##*.}" = "$pane" ] || continue
      sid="$(mux_json -r '.sessionId // empty' "$f" 2>/dev/null)"
      [ -n "$sid" ] && { printf '%s' "$sid"; return 0; }
    done
    sleep 0.5
  done
  return 1
}

# ------------------------------------------------------------ lane_env
# EXTRA ENVIRONMENT FOR EVERY LANE A HOST LAUNCHES, from hosts.conf:
#
#   [local]                                    # this machine's own lanes
#   lane_env = GH_CONFIG_DIR=~/.cache/lane-gh-empty
#   lane_env_optout = pushes from this host
#
#   [pc]                                       # lanes this machine hands to pc
#   lane_env = GH_CONFIG_DIR=~/.cache/lane-gh-empty
#
# WHY. On a machine whose account is signed in to a code host's CLI, every
# lane inherits that sign-in, and most lanes never need it: they read the
# web, download data, run a dev server. A lane that does any of that can be
# told by a page to use whatever the account can, and the only defence that
# does not depend on the lane saying no is that the sign-in is not there. A
# CLI's config dir pointed at an empty folder is exactly that, and it is one
# environment variable. The lanes that do push say so in their brief, on a
# line of its own (lane_env_optout), and start as before.
#
# WHERE IT IS APPLIED: schedule launches only (launch_schedule's new-window,
# and restore_windows for a lane that had it). The dashboard's own windows and
# windows opened by hand are not lanes and are left alone. A window `c` opens
# IS a schedule entry, so it gets it too.
#
# A HANDED ENTRY CARRIES ITS HOST'S SETTING. A `host: pc` entry is not
# launched here: host_handoff copies it to pc and pc's own watchdog opens the
# window. So [pc]'s pairs are decided HERE (the opt-out against this body)
# and travel in the copy as a `lane-env:` header, unexpanded; the far
# launcher expands ~ and $HOME with ITS HOME, creates the folders THERE, and
# adds them after its own [local] pairs. A `lane-env:` header is honoured only
# in an entry that also says `handed-from:` -- it is how a host's setting
# travels, not a per-entry knob.
#
# VALUES: one word each (pairs are split on whitespace), from a safe set of
# characters, with `~` at the start and `$HOME` / `${HOME}` the only
# expansions. Nothing is ever eval'd: hosts.conf is read, not run. A `#`
# starts a comment in hosts.conf, so a value cannot hold one.
#
# NOT FOR SECRETS: the value sits in the window's environment and in a record
# under the state folder (for the restore). Neither the log nor --check prints
# a value that is not a path.

LANE_ENV_NAME_RE='^[A-Za-z_][A-Za-z0-9_]*$'
# What the launcher itself owns: the account's profile (CLAUDE_CONFIG_DIR),
# the window's own tmux, and the two a lane cannot start without.
LANE_ENV_RESERVED=" CLAUDE_CONFIG_DIR HOME PATH TMUX TMUX_PANE "
# A name of a folder: created empty (700) when missing.
lane_env_is_dir() { case "$1" in *_DIR|*_HOME) return 0 ;; esac; return 1; }

# lane_env_parse "PAIRS": LANE_ENV_PARSED, one valid NAME=value a line, the
# last of a name winning; what is refused goes into LANE_ENV_BAD (one reason a
# line). Globals, not stdout: in a $(...) the refusals would die with the
# subshell, and a refused pair must be SAID, not silently dropped.
lane_env_parse() {
  local w name val out="" seen=" "
  LANE_ENV_BAD=""
  local -a ws=() keep=()
  read -r -a ws <<<"$1"
  for w in "${ws[@]}"; do
    case "$w" in *=*) ;; *) LANE_ENV_BAD+="\"$w\": not NAME=value"$'\n'; continue ;; esac
    name="${w%%=*}"; val="${w#*=}"
    if ! [[ "$name" =~ $LANE_ENV_NAME_RE ]]; then
      LANE_ENV_BAD+="\"$name\": not a variable name"$'\n'; continue
    fi
    case "$LANE_ENV_RESERVED" in *" $name "*) LANE_ENV_BAD+="$name: the launcher sets it itself"$'\n'; continue ;; esac
    if [[ "$val" =~ [^A-Za-z0-9_./:@%+,=~\$\{\}-] ]]; then
      LANE_ENV_BAD+="$name: the value has a character outside A-Z a-z 0-9 _ . / : @ % + , = ~ - (and \$HOME)"$'\n'; continue
    fi
    local probe="${val//\$\{HOME\}/}"; probe="${probe//\$HOME/}"
    case "$probe" in *'$'*|*'{'*|*'}'*) LANE_ENV_BAD+="$name: only \$HOME and \${HOME} are expanded"$'\n'; continue ;; esac
    # The last of a name wins, in its first place.
    case "$seen" in
      *" $name "*) local i; for i in "${!keep[@]}"; do [ "${keep[$i]%%=*}" = "$name" ] && keep[i]="$name=$val"; done ;;
      *) keep+=("$name=$val"); seen+="$name " ;;
    esac
  done
  for w in "${keep[@]}"; do out+="$w"$'\n'; done
  LANE_ENV_PARSED="$out"
}

# lane_env_optout ENTRY PHRASE: 0 when the entry's body has PHRASE as a line
# of its own (whitespace around it aside). A phrase inside a longer line is
# not an opt-out: a brief that QUOTES the rule ("lanes that do not say
# 'pushes from this host' get ...") must not opt itself out by quoting it.
lane_env_optout() {
  [ -n "$2" ] || return 1
  sched_body "$1" | awk -v p="$2" '{ gsub(/^[ \t]+|[ \t\r]+$/, "") } $0 == p { found = 1; exit } END { exit !found }'
}

# lane_env_decide SECTION ENTRY: what SECTION's lane_env gives this entry.
# LANE_ENV_PAIRS (NAME=value lines, unexpanded), LANE_ENV_WHY (one line),
# LANE_ENV_BAD (refused pairs). Returns 0 when there are pairs to apply.
lane_env_decide() {
  local sec="$1" f="$2" raw opt
  LANE_ENV_PAIRS=""; LANE_ENV_BAD=""
  raw="$(mux_host_get "$sec" lane_env)"
  if [ -z "$raw" ]; then LANE_ENV_WHY="no lane_env in hosts.conf [$sec]"; return 1; fi
  opt="$(mux_host_get "$sec" lane_env_optout)"
  if lane_env_optout "$f" "$opt"; then
    LANE_ENV_WHY="opted out: the body has the line \"$opt\" ([$sec] lane_env_optout)"
    return 1
  fi
  lane_env_parse "$raw"; LANE_ENV_PAIRS="$LANE_ENV_PARSED"
  if [ -z "$LANE_ENV_PAIRS" ]; then LANE_ENV_WHY="[$sec] lane_env has no valid pair"; return 1; fi
  if [ -n "$opt" ]; then LANE_ENV_WHY="[$sec] lane_env; the body has no line \"$opt\""
  else LANE_ENV_WHY="[$sec] lane_env; no lane_env_optout, so every lane gets it"; fi
  return 0
}

# The value as THIS machine spells it: ~ at the start, $HOME, ${HOME}.
lane_env_expand() {
  local v="$1"
  case "$v" in '~') v="$HOME" ;; '~/'*) v="$HOME/${v#\~/}" ;; esac
  v="${v//\$\{HOME\}/$HOME}"; v="${v//\$HOME/$HOME}"
  printf '%s' "$v"
}

# How --check and the log show a pair: a folder's path, never another value.
# A second argument "raw" leaves it as written: a far host spells ~ its own way.
lane_env_show() {
  local name="${1%%=*}" val="${1#*=}"
  [ "${2:-}" = raw ] || val="$(lane_env_expand "$val")"
  if lane_env_is_dir "$name"; then printf '%s=%s' "$name" "$val"; else printf '%s=(value not shown)' "$name"; fi
}

# lane_env_args PAIRS [CREATE]: LANE_ENV_ARGS (-e NAME=value, expanded here)
# and LANE_ENV_NOTES (warnings, one a line). With CREATE=1 a missing folder
# is made, empty and 700 -- the point is that it IS empty, so a CLI finds no
# sign-in there; a *_CONFIG_DIR that already holds something is said, since
# that something is what the lane will be signed in with, and the launch goes
# on (it is the operator's folder to empty, not the launcher's).
lane_env_args() {
  local pairs="$1" create="${2:-0}" p name val n
  LANE_ENV_ARGS=(); LANE_ENV_NOTES=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    name="${p%%=*}"; val="$(lane_env_expand "${p#*=}")"
    LANE_ENV_ARGS+=(-e "$name=$val")
    lane_env_is_dir "$name" || continue
    case "$val" in /*) ;; *) LANE_ENV_NOTES+="$name is not an absolute path; nothing created"$'\n'; continue ;; esac
    if [ -e "$val" ] && [ ! -d "$val" ]; then
      LANE_ENV_NOTES+="$name=$val exists and is not a folder"$'\n'
    elif [ ! -e "$val" ]; then
      if [ "$create" = 1 ]; then
        if ( umask 077; mkdir -p "$val" ) 2>/dev/null; then chmod 700 "$val" 2>/dev/null
        else LANE_ENV_NOTES+="$name=$val could not be created"$'\n'; fi
      fi
    else
      case "$name" in
        *_CONFIG_DIR)
          n="$(find "$val" -mindepth 1 -maxdepth 1 2>/dev/null | grep -c '')"
          [ "${n:-0}" -gt 0 ] && LANE_ENV_NOTES+="WARNING: $name=$val is not empty ($n entries) -- the lane sees what is in it"$'\n' ;;
      esac
    fi
  done <<<"$pairs"
}

# EVERYTHING THIS MACHINE GIVES ONE LAUNCH: [local]'s pairs, then a handed
# entry's `lane-env:` header (its sender's [<this host>] setting), the later
# of a name winning. LANE_ENV_PAIRS / LANE_ENV_WHY / LANE_ENV_BAD as above.
lane_env_for_launch() {
  local f="$1" why="" bad="" pairs="" hdr
  if lane_env_decide local "$f"; then pairs="$LANE_ENV_PAIRS"; fi
  why="$LANE_ENV_WHY"; bad="$LANE_ENV_BAD"
  hdr="$(sched_field "$f" lane-env)"
  if [ -n "$hdr" ]; then
    if [ -n "$(sched_field "$f" handed-from)" ]; then
      lane_env_parse "$(printf '%s' "$pairs" | tr '\n' ' ') $hdr"; pairs="$LANE_ENV_PARSED"
      bad+="$LANE_ENV_BAD"
      why+="; and the lane-env: its sender ($(sched_field "$f" handed-from)) set for this host"
    else
      why+="; a lane-env: header is ignored in an entry that was not handed over"
    fi
  fi
  LANE_ENV_PAIRS="$pairs"; LANE_ENV_WHY="$why"; LANE_ENV_BAD="$bad"
  [ -n "$pairs" ]
}

# The record a restore reads: what the lane STARTED with, expanded, so a
# window rebuilt after a crash comes back with the same environment rather
# than whatever hosts.conf says by then -- and above all not with the sign-in
# back. Written for every launch: an entry that got nothing removes its
# lane's old record.
LANE_ENV_REC="$STATE_DIR/lane-env"
lane_env_record() {
  local slug="$1"; shift
  [ -n "$slug" ] || return 0
  if [ $# -eq 0 ]; then rm -f "$LANE_ENV_REC/$slug"; return 0; fi
  ( umask 077; mkdir -p "$LANE_ENV_REC" && printf '%s\n' "$@" > "$LANE_ENV_REC/$slug" )
}

launch_schedule() {
  local f="$1" why="${2:-}"
  local type at title win cwd tmpl slug wname idx pane bodyf warn model effort
  local parent depth wid wd_off mon_off sid rc_on idfile pmode canon

  # NO SESSION, NO LAUNCH -- AND NO ERROR. After a reboot this daemon is back
  # (an enabled user unit) long before anyone has run muxtopus, and an item that
  # comes due then must WAIT for the session rather than be failed for a
  # condition that clears the moment someone attaches. Said once in the log,
  # not once per pass.
  if ! mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null; then
    if [ ! -f "$STATE_DIR/sched-waiting" ]; then
      log "schedule $(basename "$f"): due, but there is no tmux session '$MUX_TMUX' -- waiting for muxtopus"
      : > "$STATE_DIR/sched-waiting"
    fi
    return 1
  fi
  rm -f "$STATE_DIR/sched-waiting"
  type="$(sched_field "$f" type)"
  title="$(sched_field "$f" title)"
  win="$(sched_field "$f" window)"
  cwd="$(sched_field "$f" cwd)"
  tmpl="$(sched_field "$f" template)"
  # `model:` pins the window's model (an alias claude accepts: fable, opus,
  # sonnet, or a full id). Absent, the account's settings.json default applies.
  model="$(sched_field "$f" model)"
  case "$model" in *[!a-zA-Z0-9._\[\]-]*) log "schedule $(basename "$f"): ignoring odd model: \"$model\""; model="" ;; esac
  effort="$(sched_field "$f" effort)"
  if [ -n "$effort" ] && ! sched_effort_ok "$effort"; then
    log "schedule $(basename "$f"): ignoring odd effort: \"$effort\" (one of: $SCHED_EFFORTS)"
    effort=""
  fi
  pmode="$(sched_field "$f" permission-mode)"
  if [ -n "$pmode" ]; then
    if canon="$(sched_perm_canon "$pmode")"; then
      [ "$canon" = "$pmode" ] || log "schedule $(basename "$f"): permission-mode \"$pmode\" -> $canon"
      pmode="$canon"
    else
      log "schedule $(basename "$f"): ignoring odd permission-mode: \"$pmode\" (one of: $SCHED_PERM_MODES)"
      pmode=""
    fi
  fi

  wd_off=""; mon_off=""
  sched_off "$f" watchdog && wd_off=1
  sched_off "$f" monitor && mon_off=1
  rc_on=""
  [ "$(sched_rc "$f" | cut -f1)" = on ] && rc_on=1

  slug="$(sched_slug "$f")"
  parent="$(sched_parent "$f")"
  depth=0
  [ -n "$parent" ] && depth=$(( $(tree_depth "$parent") + 1 ))
  wname="$(tree_wname "$slug" "$depth")"
  warn="$(sched_slug_warn "$f")"
  [ -n "$warn" ] && log "schedule $(basename "$f"): $warn"
  warn="$(sched_placeholder_warn "$f")"
  [ -n "$warn" ] && log "schedule $(basename "$f"): $warn"

  # Compose what gets pasted. A plan leads with its template (the contracts
  # live there); a work item is followed by the checkpoint footer so every
  # scheduled window is resumable by construction.
  #
  # AND EVERY BODY LEADS WITH ITS OWN IDENTITY. The slug is derived out here
  # and used out here -- for the window name, the handover path and the
  # `handover.sh done` in the footer -- so the one thing the worker must not
  # have to guess is what this lane is called. Rendering it into the paste is
  # what makes the brief and the tooling incapable of disagreeing; before this,
  # a brief that named its own lane silently won and wrote a second handover.
  bodyf="$STATE_DIR/sched-body.$$"
  sched_compose "$f" "$slug" "$wname" "$parent" > "$bodyf"
  # THE IDENTITY GOES WITH THE COMMAND LINE when the CLI can take it there,
  # and at the top of the paste when it cannot (claude_probe_flags).
  local -a idargs=()
  idfile="$(sched_identity_file "$slug" "$wname")"
  # IN THIS SHELL, not in $(...): the probe caches its answers in two
  # variables, and a command substitution is a subshell that takes them with
  # it -- so every launch used to run `claude --help` again, and the banner's
  # flag would never be seen at all.
  claude_probe_flags
  if [ "$CLAUDE_IDENTITY_FLAG" = file ]; then
    idargs=(--append-system-prompt-file "$idfile")
    # ...AND ON SCREEN, where the CLI can draw it (sched_banner_settings).
    # Not with the pasted fallback: there the identity is the top of the
    # first message, visible already.
    [ "$CLAUDE_SETTINGS_FLAG" = yes ] && \
      idargs+=(--settings "$(sched_banner_settings "$slug" "$wname" "$(sched_first_line "$bodyf")")")
  else
    { cat "$idfile"; echo; cat "$bodyf"; } > "$bodyf.id" && mv "$bodyf.id" "$bodyf"
  fi

  # WHERE IT LANDS. A child goes after the LAST window of its parent's subtree,
  # which keeps a family contiguous in tmux's flat list as siblings accumulate;
  # anything else goes right after its `window:` target as before. Resolve the
  # INDEX either way -- matching -t by name errors on duplicates, and this
  # session's indices are sparse (0,1,7,8,9 today), so never assume contiguity.
  local -a targs=()
  if [ -n "$parent" ]; then
    idx="$(subtree_last_index "$parent")"
    [ -n "$idx" ] && targs=(-a -t "$MUX_TMUX:$idx")
  fi
  if [ ${#targs[@]} -eq 0 ] && [ -n "$win" ]; then
    idx="$(mux_tmux list-windows -t "$MUX_TMUX" -F '#{window_index} #{window_name}' 2>/dev/null \
           | awk -v w="$win" '$2==w{print $1; exit}')"
    [ -n "$idx" ] && targs=(-a -t "$MUX_TMUX:$idx")
  fi

  # -t pins the SESSION for the no-window case too: without it a new window
  # lands in whichever session tmux last had current, which on a box running
  # two accounts is a coin toss -- and the wrong side of it starts the work
  # under the wrong credentials.
  [ ${#targs[@]} -eq 0 ] && targs=(-t "$MUX_TMUX:")
  # BOTH IDS. The pane is what gets typed into and sampled; the window id is
  # what the tree is keyed on, because it survives a rename and a reindex while
  # the name and the index do not.
  # ON A MAC THE ACCOUNT'S ENVIRONMENT IS ~/.zshenv. tmux runs a command
  # given as several words with execvp and no shell, so claude would start
  # with only the tmux server's environment -- whatever the process that
  # started that server had, which under launchd is nearly nothing. What
  # the account sets up for its programs (its PATH, and anything Claude Code
  # needs to sign in) is in the file zsh reads for every shell, so on a Mac
  # whose login shell is zsh the lane starts as `zsh -c 'exec "$@"'`: zsh
  # reads it, then becomes claude with the same argv. Linux execs as before.
  local -a lwrap=()
  [ "${MUX_OS:-Linux}" = Darwin ] && [ "$(mux_login_shell)" = /bin/zsh ] && lwrap=(/bin/zsh -c 'exec "$@"' claude-lane)
  # THE HOST'S LANE ENVIRONMENT (lane_env above): after MUX_TMUX_ENV, so a
  # pair can never stand in for the account's profile (the reserved names).
  local p; LANE_ENV_ARGS=(); LANE_ENV_NOTES=""
  if lane_env_for_launch "$f"; then
    lane_env_args "$LANE_ENV_PAIRS" 1
    log "schedule $(basename "$f"): lane env $(while IFS= read -r p; do [ -n "$p" ] && printf '%s ' "$(lane_env_show "$p")"; done <<<"$LANE_ENV_PAIRS")-- $LANE_ENV_WHY"
  elif [ "$LANE_ENV_WHY" != "no lane_env in hosts.conf [local]" ]; then
    log "schedule $(basename "$f"): no lane env -- $LANE_ENV_WHY"
  fi
  while IFS= read -r p; do [ -n "$p" ] && log "schedule $(basename "$f"): lane env: ignored $p"; done <<<"$LANE_ENV_BAD"
  while IFS= read -r p; do [ -n "$p" ] && log "schedule $(basename "$f"): lane env: $p"; done <<<"$LANE_ENV_NOTES"
  local -a lane_env=("${LANE_ENV_ARGS[@]}")
  local -a lane_env_rec=()
  for p in "${lane_env[@]}"; do [ "$p" = -e ] || lane_env_rec+=("$p"); done
  lane_env_record "$slug" "${lane_env_rec[@]}"
  read -r pane wid < <(mux_tmux new-window -d -P -F '#{pane_id} #{window_id}' \
          "${targs[@]}" -n "$wname" -c "$cwd" \
          "${MUX_TMUX_ENV[@]}" "${lane_env[@]}" \
          "${lwrap[@]}" "$HOME/.local/bin/claude" ${model:+--model "$model"} ${effort:+--effort "$effort"} \
            ${pmode:+--permission-mode "$pmode"} "${idargs[@]}" 2>/dev/null)
  if [ -z "$pane" ]; then
    sched_mark "$f" error
    log "schedule $(basename "$f"): could not open a tmux window"
    rm -f "$bodyf"; return 1
  fi

  # THE TREE ROW GOES IN NOW, THE MOMENT THE WINDOW EXISTS -- not after the
  # paste. The row is what the dashboard's `c` follows to move you into the
  # window, so writing it last made you wait out claude's start, the trust
  # answer and the paste's one-second settle on the dashboard row instead of
  # watching them happen in the window. Measured on this box: claude is at
  # its prompt about 1 s after new-window, and the follow used to fire
  # 2-4 s after that. The row is also simply true from here on: the window
  # is open, under its parent, whether or not the rest of the launch goes
  # well -- a window that never reaches a prompt is still a window the tree
  # should draw where it belongs rather than as a stray at the bottom.
  #
  # THE PASTE IS UNAFFECTED by anyone watching: it goes to the pane id, not
  # to whichever window the client has selected, and the readiness wait reads
  # the pane's own screen.
  tree_record "$slug" "$parent" "$wid" "$pane" "$f"

  # Wait for a prompt, answering the trust dialog on the way (pane_ready).
  if ! pane_ready "$pane"; then
    sched_mark "$f" error
    if [ -n "$PANE_BYPASS_ASK" ]; then
      log "schedule $(basename "$f"): claude in $wname asks to accept Bypass Permissions mode on this machine -- not answered, nothing pasted; accept it once in that window (or set skipDangerousModePermissionPrompt in ~/.claude/settings.json) and launch again"
    elif [ -n "$PANE_ONBOARD" ]; then
      log "schedule $(basename "$f"): claude in $wname is on its first-run setup screens on this machine -- not answered, nothing pasted; run \`claude\` once at a terminal here (or finish the screens in that window) and launch again"
    else
      log "schedule $(basename "$f"): claude never reached a prompt in $wname"
    fi
    rm -f "$bodyf"; return 1
  fi

  # THE OPT-OUTS, BEFORE THE PASTE: the id exists once the prompt is up, and a
  # session that should be left alone must not be watched through its first
  # turn. Appended exactly as --optout / --monitor-optout do it. A pane no
  # session file names in time is left watched -- today's default, logged, and
  # never an error mark: the window itself is open and fine.
  if [ -n "$wd_off$mon_off" ]; then
    if sid="$(sched_pane_sid "$pane")"; then
      if [ -n "$wd_off" ]; then
        grep -qxF "$sid" "$OPTOUT" 2>/dev/null || printf '%s\n' "$sid" >> "$OPTOUT"
        log "schedule $(basename "$f"): session $sid opted out of the watchdog"
      fi
      if [ -n "$mon_off" ]; then
        grep -qxF "$sid" "$MON_OPTOUT" 2>/dev/null || printf '%s\n' "$sid" >> "$MON_OPTOUT"
        log "schedule $(basename "$f"): session $sid opted out of the monitor"
      fi
    else
      log "schedule $(basename "$f"): could not find the session id for $pane; left watched"
    fi
  fi

  # /rc, WHEN ASKED -- after readiness (a window at the trust dialog or still
  # starting has nowhere to type it) and before the paste (see sched_send_rc).
  [ -n "$rc_on" ] && sched_send_rc "$pane" "$f"

  # NOTHING TO SAY, NOTHING TYPED. An empty plan -- the dashboard's `c` with
  # no first prompt -- opens on a blank claude, which is what its row promises;
  # a paste of nothing plus Enter would be a turn spent on an empty message.
  if grep -q '[^[:space:]]' "$bodyf"; then
    pane_paste "$pane" "$bodyf"
  else
    log "schedule $(basename "$f"): empty body, nothing pasted -- $wname opens at a blank prompt"
  fi
  rm -f "$bodyf"

  sched_mark "$f" launched
  # A FRESH RESUME takes the place of the window it was written for.
  budget_close_replaced "$f"
  # WHICH GATE FIRED IS PART OF THE RECORD. "due: the budget reads fresh (4%)"
  # and "due: the session window rolled over at 10:10" are different events,
  # and a launch that cannot be explained afterwards is a launch nobody trusts.
  log "schedule $(basename "$f"): launched $wname (win $wid pane $pane) type=$type slug=$slug${parent:+ parent=$parent}${model:+ model=$model}${effort:+ effort=$effort}${pmode:+ perm=$pmode}${wd_off:+ watchdog=off}${mon_off:+ monitor=off}${rc_on:+ rc=on} -- ${why:-due}"
}

# ------------------------------------------------------------ --restore
# REBUILD THE WINDOWS OF A SNAPSHOT (docs/restore.md) into $MUX_TMUX, which
# must exist -- muxtopus makes it, and `muxtopus --restore` does both.
#
# Each row, in file order: a window at its saved index when that index is
# free, else appended, so the order holds either way and a subtree stays
# contiguous; the saved name; the saved cwd, or $HOME when the folder is
# gone. A row whose session has a transcript runs `claude --resume <sid>`
# with the saved model, effort and permission mode, then `exec bash` so a
# claude that exits leaves a shell in the right place; a row with no
# session, or one whose transcript is gone, is a plain shell there and the
# log says which. Every LANE goes back into the tree with its saved parent
# (the snapshot's own column, not its name). `status` is skipped (muxtopus draws the dashboard itself), and so
# is a session already live in this account: running this twice cannot
# resume a session twice.
#
# THE WINDOWS ARE OPENED FIRST AND WAITED FOR SECOND, so K claudes start
# side by side and the wait is the slowest one rather than the sum. The wait
# is the launcher's own (pane_ready: it answers the trust dialog and sees
# `❯`), and then NOTHING IS TYPED. A restored session comes back idle, at its
# prompt, exactly where it stopped.
#
# It used to be handed one line, "[muxtopus] restored ...; carry on" -- and
# that line is a user turn. Measured on the first reboot restore here
# (2026-10-04, nine windows): every one of the nine took it as an instruction
# and went to work at once, between 0 and 12 tool calls each, re-checking
# repos and PRs nobody had asked about -- most of them windows that had been
# idle or stalled for days. That reboot cost 9% of the account's session
# limit for nothing: each turn re-read a long transcript on a cold cache,
# while a resumed window that nobody types into costs nothing at all. A lane
# that was mid-task when the server died is not necessarily one that should
# resume unattended after a reboot, and which is which is the user's call,
# not this function's.
restore_live_sids() {
  local f pid
  for f in "$MUX_CONFIG_DIR"/sessions/*.json; do
    [ -f "$f" ] || continue
    pid="$(mux_json -r '.pid // empty' "$f" 2>/dev/null)"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || continue
    mux_json -r '.sessionId // empty' "$f" 2>/dev/null
  done
}

restore_windows() {
  local f="$1" tag a b seen lost ts live idxs
  local wid idx name cwd pane sid parent model effort pmode src pid
  local -a R_NAME=() R_PANE=() R_WID=() R_SID=() R_PARENT=() R_KIND=()
  local n=0 i k=0 plain=0 skipped=0 cmd newpane newwid newidx slug rc=0 idargs
  local -a lane_env=(); local p
  [ -f "$f" ] || { echo "restore: no snapshot at $f" >&2; return 1; }
  if ! mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null; then
    echo "restore: no tmux session '$MUX_TMUX' -- run muxtopus first (muxtopus --restore does both)" >&2
    return 1
  fi
  IFS=$'\t' read -r tag a b < "$f"
  case "$tag" in
    '#lost') lost="$a"; seen="$b" ;;
    '#seen') seen="$a"; lost="" ;;
    *) seen=""; lost="" ;;
  esac
  ts="$(date -d "@${seen:-$(date +%s)}" '+%Y-%m-%d %H:%M' 2>/dev/null)"
  live="$(restore_live_sids | paste -sd, -)"
  idxs=",$(mux_tmux list-windows -t "=$MUX_TMUX" -F '#{window_index}' 2>/dev/null | paste -sd, -),"
  log "restore: rebuilding the windows of $(basename "$f") (last seen $ts) in '$MUX_TMUX'"

  # 1. Open every window, in file order.
  while IFS=$'\t' read -r wid idx name cwd pane sid parent model effort pmode src pid; do
    case "$wid" in ''|'#'*) continue ;; esac
    [ "$name" = status ] && continue
    n=$(( n + 1 ))
    [ "$sid" = - ] && sid=""
    [ "$parent" = - ] && parent=""
    [ "$model" = - ] && model=""
    [ "$effort" = - ] && effort=""
    [ "$pmode" = - ] && pmode=""
    [ "$cwd" = - ] && cwd="$HOME"
    if [ -n "$sid" ] && [[ ",$live," == *",$sid,"* ]]; then
      skipped=$(( skipped + 1 ))
      log "restore: $name: session ${sid:0:8} is already live here; skipped"
      continue
    fi
    if [ ! -d "$cwd" ]; then
      log "restore: $name: $cwd is gone; opening in $HOME"
      cwd="$HOME"
    fi
    # The same sanity the launcher applies: an odd flag is dropped, not passed.
    case "$model" in *[!a-zA-Z0-9._\[\]-]*) model="" ;; esac
    [ -z "$effort" ] || sched_effort_ok "$effort" || effort=""
    if [ -n "$pmode" ]; then pmode="$(sched_perm_canon "$pmode")" || pmode=""; fi
    case "$sid" in *[!a-zA-Z0-9-]*) sid="" ;; esac
    local -a targs=()
    if [ -n "$idx" ] && [ "$idx" != - ] && [[ "$idxs" != *",$idx,"* ]]; then
      targs=(-t "$MUX_TMUX:$idx"); idxs="$idxs$idx,"
    else
      targs=(-t "$MUX_TMUX:")
    fi
    cmd=""; slug=""
    if [ -n "$sid" ] && transcript_of "$sid" >/dev/null; then
      # A LANE KEEPS ITS IDENTITY across the restore: the same file the
      # launcher gave it, rewritten now, on the same flag -- when the CLI
      # has it. Without the flag nothing is pasted here: the resumed
      # transcript already holds the identity its launch pasted.
      idargs=""
      slug="$(lane_slug_of "$name")"
      claude_probe_flags          # in this shell: see launch_schedule
      if [ -n "$slug" ] && { [ -n "$parent" ] || tree_is_lane "$slug" "$wid" "$pane"; } \
         && [ "$CLAUDE_IDENTITY_FLAG" = file ]; then
        idargs=" --append-system-prompt-file $(sched_identity_file "$slug" "$name")"
        # The banner comes back on --resume too (SessionStart's "resume"),
        # so a restored lane says which one it is as a launched one does.
        [ "$CLAUDE_SETTINGS_FLAG" = yes ] && \
          idargs="$idargs --settings $(sched_banner_settings "$slug" "$name" "Restored: resuming session ${sid:0:8}; nothing is pasted.")"
      fi
      cmd="$HOME/.local/bin/claude --resume $sid${model:+ --model $model}${effort:+ --effort $effort}${pmode:+ --permission-mode $pmode}$idargs; exec bash"
    elif [ -n "$sid" ]; then
      log "restore: $name: no transcript for session $sid; a plain window in $cwd"
    fi
    # A LANE COMES BACK WITH THE ENVIRONMENT IT STARTED WITH (lane_env_record):
    # a lane launched without the account's sign-in must not get it back from
    # a crash. Its folders are made again if the reboot took them (a tmpfs).
    lane_env=()
    if [ -n "$cmd" ] && [ -n "${slug:-}" ] && [ -s "$LANE_ENV_REC/$slug" ]; then
      lane_env_args "$(cat "$LANE_ENV_REC/$slug")" 1
      lane_env=("${LANE_ENV_ARGS[@]}")
      log "restore: $name: lane env $(( ${#lane_env[@]} / 2 )) variable(s) from its launch"
      while IFS= read -r p; do [ -n "$p" ] && log "restore: $name: lane env: $p"; done <<<"$LANE_ENV_NOTES"
    fi
    # The index it actually got is read back: an appended window takes the
    # lowest free index, which may be the one the next row would ask for.
    if [ -n "$cmd" ]; then
      read -r newpane newwid newidx < <(mux_tmux new-window -d -P -F '#{pane_id} #{window_id} #{window_index}' \
        "${targs[@]}" -n "$name" -c "$cwd" "${MUX_TMUX_ENV[@]}" "${lane_env[@]}" "$cmd" 2>/dev/null)
    else
      read -r newpane newwid newidx < <(mux_tmux new-window -d -P -F '#{pane_id} #{window_id} #{window_index}' \
        "${targs[@]}" -n "$name" -c "$cwd" "${MUX_TMUX_ENV[@]}" 2>/dev/null)
    fi
    if [ -z "$newpane" ]; then
      log "restore: $name: could not open a tmux window"; rc=1
      continue
    fi
    idxs="$idxs${newidx:--},"
    R_NAME+=("$name"); R_PANE+=("$newpane"); R_WID+=("$newwid"); R_SID+=("$sid")
    R_PARENT+=("$parent")
    if [ -n "$cmd" ]; then R_KIND+=(claude); else R_KIND+=(plain); plain=$(( plain + 1 )); fi
  done < "$f"

  # 2. The tree, in the same order, so a parent's row exists before its child's.
  #
  # WHICH WINDOWS GET A ROW was the ➥ prefix's question and is now the
  # snapshot's own: a row whose `parent` column is filled is a lane by
  # construction, and tree_is_lane answers for the roots. The name was always
  # the weakest evidence here -- windows.tsv has carried the parentage in its
  # own column all along, and this line was asking the display name for
  # something the file next to it already knew.
  for i in "${!R_NAME[@]}"; do
    slug="$(lane_slug_of "${R_NAME[$i]}")"
    [ -n "$slug" ] || continue
    [ -n "${R_PARENT[$i]}" ] || tree_is_lane "$slug" "${R_WID[$i]}" "${R_PANE[$i]}" || continue
    tree_record "$slug" "${R_PARENT[$i]}" "${R_WID[$i]}" "${R_PANE[$i]}" "(restored)"
  done

  # 3. Wait for each claude to reach its prompt. Nothing is pasted (above).
  for i in "${!R_NAME[@]}"; do
    [ "${R_KIND[$i]}" = claude ] || continue
    if pane_ready "${R_PANE[$i]}"; then
      k=$(( k + 1 ))
      log "restore: ${R_NAME[$i]}: resumed ${R_SID[$i]:0:8} in win ${R_WID[$i]} pane ${R_PANE[$i]}${PANE_TRUSTED:+ (trusted the folder)}"
    else
      log "restore: ${R_NAME[$i]}: claude never reached a prompt in win ${R_WID[$i]}${PANE_BYPASS_ASK:+ (it asks to accept Bypass Permissions mode)}; left as it is"
      rc=1
    fi
  done
  log "restore: done -- $k resumed, $plain plain, $skipped skipped, of $n row(s) from $(basename "$f")"
  echo "restored $k window(s) with their sessions, $plain plain, $skipped already live (of $n, last seen $ts)"
  [ "$f" = "$SNAPSHOT_LAST" ] && mv "$f" "$STATE_DIR/windows.restored.tsv"
  return "$rc"
}

# ------------------------------------------------------------- --check
# RESOLVE ONE ENTRY AND PRINT EVERY DERIVED THING, WITHOUT LAUNCHING ANYTHING.
#
# This exists because there was no way to validate an entry before it fired.
# Both of today's were verified by hand-reimplementing the parser -- awk per
# field, the slug's tr, counting body lines after the --- -- and a malformed
# one is skipped in silence and simply never runs. Everything printed here is
# computed by the same functions the executor uses, sched_compose included, so
# what it reports and what happens cannot drift apart.
#
# Exit: 0 the entry is runnable, 1 it can never run, 2 it cannot be judged.
sched_resolve_file() {
  local a="$1"
  [ -f "$a" ] && { printf '%s' "$a"; return 0; }
  [ -f "$SCHEDULES/$a" ] && { printf '%s' "$SCHEDULES/$a"; return 0; }
  [ -f "$SCHEDULES/$a.md" ] && { printf '%s' "$SCHEDULES/$a.md"; return 0; }
  # ...or the SLUG of an entry, which is the name a lane is known by everywhere
  # else, and therefore the one a hand reaches for.
  local f
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    case "$f" in */README.md) continue ;; esac
    [ "$(sched_slug "$f")" = "$a" ] && { printf '%s' "$f"; return 0; }
  done
  return 1
}

kv() { printf '  %-14s %s\n' "$1" "$2"; }

# --check's lane env lines: where the entry would run, which section's
# lane_env applies, and why or why not -- the opt-out phrase found or not.
# 1 when a pair is refused (a hosts.conf to fix), 0 otherwise.
sched_check_lane_env() {
  local f="$1" h p rc=0 lab="lane env"
  h="$(MEM_HELD=0 sched_host "$f")"
  if [ "$h" = local ]; then
    kv host "local   (this machine opens the window)"
    lane_env_for_launch "$f"
  else
    kv host "$h   (handed to $h; its watchdog opens the window${MUXTOPUS_LANE_HOST:+; a :held knob is read as not held})"
    lane_env_decide "$h" "$f"
  fi
  if [ -n "$LANE_ENV_PAIRS" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      kv "$lab" "$(lane_env_show "$p" "$( [ "$h" = local ] || echo raw)")"; lab=""
    done <<<"$LANE_ENV_PAIRS"
    if [ "$h" = local ]; then kv "" "(applied: $LANE_ENV_WHY)"
    else kv "" "(sent with the entry and applied there, after $h's own [local] lane_env: $LANE_ENV_WHY)"; fi
  else
    kv "$lab" "none -- $LANE_ENV_WHY"
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    kv "" "IGNORED: $p"; rc=1
  done <<<"$LANE_ENV_BAD"
  return "$rc"
}

sched_check_one() {
  local f="$1" body="${2:-}"
  local type at title win cwd tmpl st slug wname warn now rc idx nlines nbytes rcout=0
  local parent depth after blocked pwarn resolved model effort rcv
  type="$(sched_field "$f" type)"; at="$(sched_field "$f" at)"
  title="$(sched_field "$f" title)"; win="$(sched_field "$f" window)"
  cwd="$(sched_field "$f" cwd)"; tmpl="$(sched_field "$f" template)"
  st="$(sched_field "$f" status)"
  slug="$(sched_slug "$f")"; warn="$(sched_slug_warn "$f")"
  parent="$(sched_parent "$f")"; depth=0
  [ -n "$parent" ] && depth=$(( $(tree_depth "$parent") + 1 ))
  wname="$(tree_wname "$slug" "$depth")"
  now="$(date +%s)"

  echo "$(basename "$f")"
  kv type "${type:-(missing)}"
  kv at "${at:-(missing)}"
  kv priority "$(budget_prio_of_entry "$f")$( [ -z "$(sched_field "$f" priority)" ] && printf " (no priority: field -- p1)")"
  kv title "${title:-(none)}"
  model="$(sched_field "$f" model)"
  kv model "${model:-(account default from settings.json)}"
  effort="$(sched_field "$f" effort)"
  if [ -z "$effort" ]; then
    kv effort "(account default -- no --effort flag is passed)"
  elif sched_effort_ok "$effort"; then
    kv effort "$effort   (claude --effort $effort)"
  else
    kv effort "$effort   -- not one of: $SCHED_EFFORTS; it is DROPPED and no flag is passed"
  fi
  pmode="$(sched_field "$f" permission-mode)"
  if [ -z "$pmode" ]; then
    kv permission "(the account's own defaultMode -- no --permission-mode flag is passed)"
  elif canon="$(sched_perm_canon "$pmode")"; then
    if [ "$canon" = "$pmode" ]; then kv permission "$pmode   (claude --permission-mode $pmode)"
    else kv permission "$pmode   -> $canon (claude --permission-mode $canon)"; fi
  else
    kv permission "$pmode   -- not one of: $SCHED_PERM_MODES; it is DROPPED and no flag is passed"
  fi
  if sched_off "$f" watchdog; then kv watchdog "opted out at launch"
  else kv watchdog "covered (default)"; fi
  if sched_off "$f" monitor; then kv monitor "opted out at launch"
  else kv monitor "covered (default)"; fi
  rcv="$(sched_rc "$f")"
  if [ "${rcv%%$'\t'*}" = on ]; then kv rc "on   -- /rc is sent once the window is ready ($(cut -f2 <<<"$rcv"))"
  else kv rc "off   ($(cut -f2 <<<"$rcv"))"; fi
  if [ -n "$(sched_field "$f" slug)" ]; then kv slug "$slug   (pinned by slug:)"
  elif [ -n "$title" ]; then kv slug "$slug   (derived from title: \"$title\")"
  else kv slug "$slug   (derived from the filename)"; fi
  kv "window name" "$wname"
  if [ -n "$parent" ]; then
    kv parent "$parent   (depth $depth -- this window is drawn under it)"
  else
    kv parent "(none -- a root window)"
  fi
  if [ -n "$cwd" ] && [ -d "$cwd" ]; then kv cwd "$cwd"
  else kv cwd "${cwd:-(missing)}   -- NOT A DIRECTORY"; rcout=1; fi
  if [ -n "$tmpl" ]; then
    if [ -f "$SCHEDULES/templates/$tmpl.md" ]; then
      kv template "$tmpl   ($SCHEDULES/templates/$tmpl.md)"
      if [ "$type" = work ]; then kv "" "(pasted first, then the body, then the handover footer)"
      else kv "" "(pasted first, then the body)"; fi
    else
      kv template "$tmpl   -- NOT IN templates/"; rcout=1
      kv "" "(so nothing is prepended: the body is pasted on its own)"
    fi
  fi
  kv status "${st:-(missing)}"
  # inputs: every path, and whether it may be listed at all. "Not here now"
  # is not a fault of the entry -- the file may arrive, or live on its host --
  # but a path that is refused is: the entry can never launch with it.
  local inp iwhy ihost n_in=0
  ihost="$(sched_host "$f")"
  while IFS= read -r inp; do
    [ -n "$inp" ] || continue
    n_in=$(( n_in + 1 ))
    [ "$n_in" = 1 ] && kv inputs "relative to ~/$(rel_home "$INPUTS_ROOT"); tested on $([ "$ihost" = local ] && printf 'this machine' || printf '%s' "$ihost") right before the launch -- one missing: not started (blocked: inputs missing)"
    if iwhy="$(input_refused "$inp")"; then kv "" "-- inputs: $inp is refused: $iwhy"; rcout=1
    elif [ "$ihost" != local ]; then kv "" "$inp"
    elif [ -e "$INPUTS_ROOT/$inp" ]; then kv "" "$inp   (here)"
    else kv "" "$inp   (not here now -- it would hold the launch)"; fi
  done < <(sched_inputs "$f")
  after="$(sched_field "$f" after)"
  blocked=""
  if [ -n "$after" ]; then
    sched_after_ok "$after" "$slug"; rc=$?
    [ "$rc" = 1 ] && blocked=1
    [ "$rc" = 2 ] && rcout=1
    kv after "$SCHED_WHY_TXT"
    # THE PER-LANE BREAKDOWN, only for a list: the verdict names the first lane
    # still holding, which is the one to act on, but "why is this still
    # blocked" is a question about all of them.
    local -a adeps=(); local d r drc
    while IFS= read -r d; do [ -n "$d" ] && adeps+=("$d"); done < <(sched_after_deps "$after")
    if [ "${#adeps[@]}" -gt 1 ] && [ "$rc" != 2 ]; then
      for d in "${adeps[@]}"; do
        r="$(sched_dep_state "$d")"; drc=$?
        if [ "$drc" = 0 ]; then kv "" "  $d: finished -- $r"
        else kv "" "  $d: HOLDING -- $r"; fi
      done
    fi
  fi
  if [ -f "$HANDOVERS/STATUS-$slug.md" ]; then
    kv handover "$HANDOVERS/STATUS-$slug.md   (open, $(date -r "$HANDOVERS/STATUS-$slug.md" '+%b %d %H:%M'))"
  elif [ -f "$HANDOVERS/done/STATUS-$slug.md" ]; then
    kv handover "$HANDOVERS/STATUS-$slug.md   (already done)"
  else
    kv handover "$HANDOVERS/STATUS-$slug.md   (not written yet)"
  fi
  kv "finish with" "handover.sh done $slug"
  sched_check_lane_env "$f" || rcout=1
  # Only an entry still to run: a launched one ran somewhere.
  case "$st" in
    ''|pending)
      if host_refuses_lanes "$(MEM_HELD=0 sched_host "$f")"; then
        kv "" "-- host: CAN NEVER RUN: $HOST_WHY"; rcout=1
      fi ;;
  esac

  # WHERE THE WINDOW LANDS, resolved against the live session exactly as the
  # launcher resolves it -- by INDEX, because -t by name errors on duplicates
  # and this session's indices are sparse.
  if ! mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null; then
    kv "insert after" "(session '$MUX_TMUX' is not running -- the launch would WAIT for muxtopus)"
  elif [ -n "$parent" ] && [ -n "$(subtree_last_index "$parent")" ]; then
    kv "insert after" "$MUX_TMUX:$(subtree_last_index "$parent") -- the last window of $parent's subtree"
  elif [ -n "$win" ]; then
    idx="$(mux_tmux list-windows -t "$MUX_TMUX" -F '#{window_index} #{window_name}' 2>/dev/null \
           | awk -v w="$win" '$2==w{print $1; exit}')"
    if [ -n "$idx" ]; then kv "insert after" "$win = $MUX_TMUX:$idx"
    else kv "insert after" "$win -- NO SUCH WINDOW, so it lands at the end"; fi
  else
    kv "insert after" "(no window: -- lands at the end of $MUX_TMUX)"
  fi

  nlines="$(sched_body "$f" | grep -c '' 2>/dev/null)"
  nbytes="$(sched_compose "$f" "$slug" "$wname" "$parent" | wc -c)"
  local parts=""
  sched_template_file "$f" >/dev/null && parts="template + "
  parts="${parts}body"
  [ "$type" = work ] && parts="$parts + handover footer"
  # NOT grep -q: under pipefail, -q exits at the first match and a compose
  # still writing takes SIGPIPE, so the pipeline fails and a 6 KB body was
  # reported "empty" -- measured 1 run in 100 under load on this box. Plain
  # grep reads to the end.
  if sched_compose "$f" "$slug" "$wname" "$parent" | grep '[^[:space:]]' >/dev/null; then
    kv body "${nlines:-0} lines; ${nbytes} bytes pasted in all ($parts)"
  else
    kv body "empty -- nothing is pasted; the window opens at a blank prompt"
  fi
  kv identity "$STATE_DIR/identity/$slug.md, on claude's --append-system-prompt-file (pasted first instead if the CLI lacks it)"
  kv "" "and shown in the window as a SessionStart message ($STATE_DIR/identity/$slug.settings.json, on --settings), no turn spent"
  if [ "$type" = work ] && ! sched_has_prompt "$f"; then
    kv "" "-- EMPTY BODY: a work item with nothing to paste is skipped"; rcout=1
  fi
  case "$type" in plan|work) ;; *) kv "" "-- type must be plan or work"; rcout=1 ;; esac

  [ -n "$warn" ] && printf '  %-14s %s\n' WARNING "$warn"
  if [ "$(head -1 "$f" 2>/dev/null)" = "---" ]; then
    printf '  %-14s %s\n' WARNING "the file starts with a '---' line: every field above reads empty; the watchdog drops that line on its next pass (mux-lint does it now)"
  fi
  pwarn="$(sched_placeholder_warn "$f")"
  [ -n "$pwarn" ] && printf '  %-14s %s\n' WARNING "$pwarn"
  # A NEW ENTRY WHOSE SLUG IS AN OPEN WINDOW'S NAME: the two are different
  # lanes; `after:` follows the one this schedule launches, never the window.
  if [ "$st" = pending ] && [ "$(tree_field "$slug" 6)" != "$(basename "$f")" ] \
     && mux_tmux list-windows -a -F '#{window_name}' 2>/dev/null | sed 's/➥//g' | grep -qxF "$slug"; then
    printf '  %-14s %s\n' WARNING "an open window is already named \"$slug\" and this schedule did not launch it; it is not this lane (set slug: to a different name, or close that window)"
  fi
  resolved="$(sched_placeholders "$f" | paste -sd' ' -)"
  [ -n "$resolved" ] && kv placeholders "$resolved"

  sched_due "$at" "$now"; rc=$?
  case "$rc" in
    0) if [ "$st" = pending ] && mem_check peek && [ "$MEM_HELD" = 1 ]; then
         kv verdict "HELD -- due ($SCHED_WHY_TXT), but $MEM_WHY"
       elif [ "$st" = pending ] && budget_check \
            && ! budget_gate "$(budget_prio_of_entry "$f")" \
                 "$([ "$at" = reset ] || [ -n "$(sched_field "$f" resume)" ] && echo 1 || echo 0)"; then
         kv verdict "HELD -- due ($SCHED_WHY_TXT), but $BG_HOLD_WHY"
       else
         kv verdict "DUE NOW -- $SCHED_WHY_TXT"
       fi ;;
    1) kv verdict "not yet -- $SCHED_WHY_TXT" ;;
    2) kv verdict "$SCHED_WHY_TXT"; [ "$rcout" = 0 ] && rcout=2 ;;
  esac
  if [ -n "$blocked" ]; then
    kv "" "HELD by after: whatever the clock says above."
  fi
  if [ "$st" != pending ]; then
    kv "" "(status is '${st:-}' -- only a pending entry is ever looked at)"
  fi
  if [ "$rcout" = 1 ]; then
    kv "" "THIS ENTRY CAN NEVER RUN as written."
  fi
  if [ -n "$body" ]; then
    echo
    echo "--- the identity, in the system prompt -----------------------------"
    sched_identity "$slug" "$wname"
    echo "--- what would be pasted -------------------------------------------"
    sched_compose "$f" "$slug" "$wname" "$parent"
    echo "--------------------------------------------------------------------"
  fi
  return "$rcout"
}

# A NAME ENDING IN '-' THAT IS NO ONE ENTRY IS A WAVE: every entry whose
# basename or slug starts with it, each checked in full, and the exit code the
# worst of them. An orchestrator names its lanes <slug>-<lane> and its
# integrate entry <slug>-integrate, and orchestrate.md's step 5 tells it to run
# `--check <slug>-` before it ends its turn. Resolving ONE entry, that step
# failed for every wave: measured 2026-09-24, `--check orch-impl-` printed "no
# schedule entry matching" and exited 2 with seven orch-impl-*.md in the folder. An
# exact match is tried first and wins, so every name that resolved before
# still resolves to the same one entry. A prefix that matches nothing is still
# "no schedule entry matching", exit 2: an orchestrator that typos its own
# slug must not read an empty report as a clean one.
sched_check() {
  local a="${1:-}" body="${2:-}" f rc=0 one n=0
  if [ -n "$a" ]; then
    if f="$(sched_resolve_file "$a")"; then
      sched_check_one "$f" "$body"; return $?
    fi
    case "$a" in
      *-)
        for f in "$SCHEDULES"/*.md; do
          [ -f "$f" ] || continue
          case "$f" in */README.md) continue ;; esac
          # Quoted, so a '*' or '[' in the argument is a character, not a glob.
          case "$(basename "$f")" in
            "$a"*) ;;
            *) case "$(sched_slug "$f")" in "$a"*) ;; *) continue ;; esac ;;
          esac
          sched_check_one "$f" "$body"; one=$?; n=$((n + 1))
          [ "$one" -gt "$rc" ] && rc="$one"
          echo
        done ;;
    esac
    [ "$n" -gt 0 ] || {
      echo "no schedule entry matching '$a' in $SCHEDULES" >&2; return 2; }
    return "$rc"
  fi
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    case "$f" in */README.md) continue ;; esac
    sched_check_one "$f" ""; one=$?
    [ "$one" -gt "$rc" ] && rc="$one"
    echo
  done
  return "$rc"
}

# A YAML-STYLE LEADING `---` EMPTIES THE FRONT MATTER for every reader here:
# they all stop at the first `---`, so the entry has no type and no status and
# is skipped as "not pending" -- the silent never-launches of mux-lint's
# header. The line is dropped, once, and said in the log; only when a later
# `---` closes the front matter (dropping it otherwise would make the whole
# file front matter). mux-lint does the same the moment a session writes one.
sched_front_fix() {
  local f="$1" tmp
  IFS= read -r tmp < "$f" 2>/dev/null || return 0
  [ "$tmp" = "---" ] || return 0
  [ "$(grep -c '^---$' "$f")" -ge 2 ] || return 0
  tmp="$(mktemp "$f.XXXXXX")" || return 0
  if tail -n +2 "$f" > "$tmp" && mv -f "$tmp" "$f"; then
    log "schedule $(basename "$f"): dropped a leading '---' line (YAML-style front matter reads as empty here; an entry starts with type:)"
  else
    rm -f "$tmp"
  fi
}

# One pass over the folder. Gated on the same master switch as the restart
# prompt -- opening a window spends tokens exactly the way re-prompting does --
# and a dry run reports without acting, like everywhere else in this file.
#
# EVERY PENDING ENTRY LEAVES A VERDICT behind, whether or not it ran. The three
# reasons an entry used to do nothing -- unparseable, undue, or waiting on a
# usage figure that never arrived -- were indistinguishable from outside, and
# the third one never resolved. Now each writes its sentence to SCHED_WHY, the
# dashboard renders it, and the log takes the changes.
check_schedules() {
  [ -f "$ENABLED" ] || return 0
  [ "$DRY" = 1 ] && return 0
  # Before the folder test: the badge is about the machine, and it is drawn
  # whether or not anything is scheduled.
  mem_check
  [ "$MEM_HELD" = 1 ] && mem_stop_dev
  budget_check
  if [ ! -d "$SCHEDULES" ]; then budget_publish 0; return 0; fi
  # sched-why.tsv is fresh this pass: the notifications may judge it.
  SCHED_RAN=1
  local f now st type at cwd rc probe=0 after dep_ok prio waved why bheld=0 bwhy="" host
  local -a due=()
  usage_pick
  now="$(date +%s)"
  : > "$SCHED_WHY.tmp"
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    case "$f" in */README.md) continue ;; esac
    sched_front_fix "$f"
    st="$(sched_field "$f" status)"
    [ "$st" = pending ] || continue
    type="$(sched_field "$f" type)"
    at="$(sched_field "$f" at)"
    cwd="$(sched_field "$f" cwd)"
    case "$type" in
      plan|work) ;;
      *) sched_note "$f" stalled "STALLED: type must be plan or work, not \"${type:-}\""; continue ;;
    esac
    host="$(sched_host "$f")"
    # A folder on another host is that host's to have; host_handoff's launch
    # there says so if it does not.
    if [ -z "$cwd" ] || { [ "$host" = local ] && [ ! -d "$cwd" ]; }; then
      sched_note "$f" stalled "STALLED: cwd \"${cwd:-}\" is not a directory"; continue
    fi
    if [ "$type" = work ] && ! sched_has_prompt "$f"; then
      sched_note "$f" stalled "STALLED: a work item with an empty prompt body and no template has nothing to paste"; continue
    fi

    # THE DEPENDENCY IS ASKED FIRST. An entry held behind another lane is not
    # "not yet due" -- the clock may well have passed -- and calling it due
    # would be a lie the log then repeats.
    after="$(sched_field "$f" after)"
    dep_ok=""
    if [ -n "$after" ]; then
      sched_after_ok "$after" "$(sched_slug "$f")"; rc=$?
      case "$rc" in
        2) sched_note "$f" stalled "$SCHED_WHY_TXT"; continue ;;
        1) sched_note "$f" blocked "$SCHED_WHY_TXT"; continue ;;
      esac
      dep_ok="$SCHED_WHY_TXT"
    fi

    sched_due "$at" "$now"; rc=$?
    case "$rc" in
      2) sched_note "$f" stalled "$SCHED_WHY_TXT"
         [ "$SCHED_WANT_PROBE" = 1 ] && probe=1
         continue ;;
      1) sched_note "$f" waiting "$SCHED_WHY_TXT"; continue ;;
    esac
    # HELD IS ASKED LAST, of an entry that would otherwise launch now. An
    # entry still waiting for its time or its dependency says that instead,
    # which is the more useful sentence; this one only replaces "due".
    # ANOTHER HOST: this machine's memory is not what holds it; that host's
    # lane count and whether it answers are.
    if host_refuses_lanes "$host"; then
      sched_note "$f" held "held: $HOST_WHY"; continue
    elif [ "$host" != local ]; then
      host_capacity "$host" || { sched_note "$f" held "held: $HOST_WHY"; continue; }
    elif [ "$MEM_HELD" = 1 ]; then
      sched_note "$f" held "$MEM_WHY"; continue
    fi
    # ITS DECLARED INPUTS, on the machine that would run it -- asked of an
    # entry that would otherwise launch now, so a lane waiting for its time
    # costs no ssh call. Missing: not started, and the orchestrator told once.
    if sched_brief_short "$f"; then
      sched_note "$f" held "$BRIEF_WHY"
      if [ ! -f "$STATE_DIR/brief-short.$(basename "$f")" ]; then
        log "schedule $(basename "$f"): $BRIEF_WHY"
        : > "$STATE_DIR/brief-short.$(basename "$f")"
      fi
      continue
    fi
    rm -f "$STATE_DIR/brief-short.$(basename "$f")"
    inputs_check "$f" "$host"; rc=$?
    case "$rc" in
      1) sched_note "$f" blocked "$INPUTS_WHY"; inputs_tell "$f" "$host"; continue ;;
      2) sched_note "$f" stalled "$INPUTS_WHY"; continue ;;
      3) sched_note "$f" held "$INPUTS_WHY"; continue ;;
    esac
    inputs_clear "$f"
    # DUE: judged by the budget below, in priority order, not here.
    prio="$(budget_prio_of_entry "$f")"
    due+=("$(budget_prio_rank "$prio")"$'\t'"$prio"$'\t'"$f"$'\t'"$SCHED_WHY_TXT${dep_ok:+; $dep_ok}"$'\t'"$host")
  done
  # THE DUE ENTRIES IN PRIORITY ORDER -- release first, p2 last; within a
  # class the file order the loop used to launch in. The budget is asked
  # once per entry, and each launch counts against the next, so when only
  # two may start the two that start are the two that matter most.
  if [ ${#due[@]} -gt 0 ]; then
    # fd 9, not stdin: the launcher runs tmux and claude, and anything in
    # it that reads stdin would eat the rest of this list.
    while IFS=$'\t' read -r -u 9 _ prio f why host; do
      [ -n "$f" ] || continue
      at="$(sched_field "$f" at)"
      waved=0
      { [ "$at" = reset ] || [ -n "$(sched_field "$f" resume)" ]; } && waved=1
      if ! budget_gate "$prio" "$waved"; then
        sched_note "$f" held "$BG_HOLD_WHY"
        bheld=$(( bheld + 1 )); [ -n "$bwhy" ] || bwhy="$BG_HOLD_WHY"
        continue
      fi
      sched_note "$f" due "$why"
      if [ "${host:-local}" != local ]; then
        if host_handoff "$f" "$host" "$why"; then
          [ "$waved" = 1 ] && budget_started wave "$(sched_slug "$f")" \
                           || budget_started launch "$(sched_slug "$f")"
        fi
      elif launch_schedule "$f" "$why"; then
        [ "$waved" = 1 ] && budget_started wave "$(sched_slug "$f")" \
                         || budget_started launch "$(sched_slug "$f")"
      fi
    done 9< <(printf '%s\n' "${due[@]}" | sort -t$'\t' -s -k1,1n)
  fi
  budget_publish "$bheld" "$bwhy"
  mv "$SCHED_WHY.tmp" "$SCHED_WHY" 2>/dev/null
  [ "$probe" = 1 ] && sched_request_probe
  return 0
}

# A NUDGE IS ANSWERED HERE, NOT AFTER THE PASS. --nudge used to do nothing but
# cut the sleep short, and the pass it woke then did everything it always
# does -- read every session's transcript, capture every pane, sweep the
# repos, snapshot the windows -- before it reached check_schedules. Measured
# on this box with 19 sessions open: a pass is 5.5-9.5 s (heartbeat gaps of
# 35.5-39.5 s against a 30 s sleep), so `c` sat on the dashboard for that
# long before the launcher even started, and longer when the nudge landed
# mid-pass just after its own check_schedules. That was the "several
# seconds" the user saw; claude itself starts in about one.
#
# So the pass calls this at the top of every session it scans, once after the
# scan, and the loop once after the pass and once on waking: a nudge waits
# for one session's work at most, never for the scan. check_schedules is the
# whole of the schedule side and stands on its own -- it reads the entries,
# the tree and the PREVIOUS pass's status file (the one being written is
# still $STATUS.tmp), and republishes sched-why whole -- so running it here
# and again at the pass's usual place is the same work done twice, and an
# entry launched here is no longer pending there. Every variable in it and
# in launch_schedule is local, so it cannot disturb the session loop it runs
# inside.
#
# A NO-OP OUTSIDE THE DAEMON: only the daemon traps SIGCONT, so --once and
# the plain one-shot run never have _NUDGED set.
_NUDGED=""
nudge_point() {
  [ -n "$_NUDGED" ] || return 0
  _NUDGED=""
  check_schedules
}

# Last time we prompted this session, as an epoch. The prompted file is the
# dedupe ledger and now carries the moment too, so one file answers both
# "have we already handled this limit" and "when did it last get restarted".
last_resumed() {
  awk -F'\t' -v s="$1" '$1==s && $3!="" {v=$3} END{print (v?v:"-")}' "$PROMPTED" 2>/dev/null || echo -
}

model_of() {
  local f="$1" m
  m="$(tail -c 400000 "$f" 2>/dev/null | grep '"usage"' | tail -5 \
       | mux_json -r '.message.model // empty' 2>/dev/null \
       | grep -v '^<' | tail -1)"
  # claude-opus-4-8 -> opus-4-8; the vendor prefix is the same on every row.
  printf '%s' "${m#claude-}"
}

# Uncommitted work, published for the dashboard because that process must not
# fork per frame. Only trees with something to lose are listed, so the common
# answer is an empty file. -uno skips untracked scanning, which is the slow half
# of git status and not what "work I could lose" means here -- an untracked
# scratch file is noise, a modified tracked file is not.
#
# AN UNPUSHED COMMIT IS WORK I COULD LOSE TOO, in exactly the sense above: a
# clean tree three commits ahead of its upstream exists on this disk and
# nowhere else. So a row is written when the tree is dirty OR ahead, and it
# carries three more columns after the original three:
#
#   path  name  changed  branch  ahead  behind
#
# APPENDED, never interleaved: the dashboard's reader is positional and takes
# any row of three or more, so an older dashboard reading this file keeps
# every field it knew (a clean-but-ahead tree reaches it as a true 0 files).
#
# AHEAD AND BEHIND ARE `-` WHEN THEY CANNOT BE KNOWN, never 0. A branch with no
# upstream, a detached HEAD, an upstream whose remote-tracking ref is gone:
# rev-list fails, and "0 unpushed" there would be a guess dressed as a count.
# `-` means "not measurable", and such a tree is listed only if it is dirty.
# The detached HEAD's branch is `-` as well rather than its short sha: the
# column answers "which branch", a sha in it reads as a branch name, and the
# row's path already says which checkout it is.
#
# NO NETWORK. The counts are against the LAST-FETCHED upstream -- this never
# fetches, so "behind" is only as fresh as the last `git fetch` somebody ran.
# The open-PR count that would complete the picture is deliberately not here:
# it needs `gh` and a network, a fresh machine has neither, and a hung call
# would hold up the pass that restarts limited windows.
#
# WHAT IT COSTS, measured on this box: 76 checkouts under ~/.code; the
# status loop alone took 0.31-0.35 s wall, and the two added calls per
# checkout (symbolic-ref, rev-list) added 0.40-0.44 s; the whole sweep as
# written here, 0.82 s, once per REPO_EVERY (120 s). 23 of the 76 had no
# usable upstream and 12 were detached -- `-` is the common case, not a
# corner.
# A detached HEAD skips the rev-list, whose answer would be `-` anyway.
sweep_repos() {
  local last=0 now d n name br ab ahead behind
  [ -f "$REPOS_AT" ] && read -r last < "$REPOS_AT" 2>/dev/null
  now="$(date +%s)"
  [ $(( now - ${last:-0} )) -lt "$REPO_EVERY" ] && return 0
  : > "$REPOS.tmp"
  for d in "$HOME"/.code/*/ "$HOME"/.code/*/*/; do
    [ -e "$d/.git" ] || continue
    n="$(git -C "$d" status --porcelain -uno 2>/dev/null | wc -l)"
    ahead=-; behind=-
    br="$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null)"
    if [ -n "$br" ]; then
      # LEFT IS THE UPSTREAM: `@{u}...HEAD` counts upstream-only commits
      # first (behind), then ours (ahead). Anything but two numbers -- no
      # upstream, a gone remote ref, a git that errors -- stays `-`.
      ab="$(git -C "$d" rev-list --left-right --count '@{u}...HEAD' 2>/dev/null)"
      case "$ab" in
        [0-9]*[[:space:]][0-9]*) read -r behind ahead <<< "$ab"
          case "$behind$ahead" in *[!0-9]*) ahead=-; behind=- ;; esac ;;
      esac
    else
      br=-
    fi
    case "$ahead" in -|0) [ "${n:-0}" -gt 0 ] || continue ;; esac
    name="${d%/}"; name="${name##*/}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${d%/}" "$name" "${n:-0}" "$br" "$ahead" "$behind" >> "$REPOS.tmp"
  done
  mv "$REPOS.tmp" "$REPOS"
  printf '%s\n' "$now" > "$REPOS_AT"
}

# IS THERE A NEWER MUXTOPUS. Two halves, and they are deliberately not the
# same clock: the CHECK runs at most every MUXTOPUS_UPDATE_EVERY hours and is
# shared by every account, while the TELLING is per account, because the
# switch and the chat are. Neither half ever installs anything -- that needs a
# hand on the dashboard's confirm row or `muxtopus update --apply --yes`.
#
# THE GATE IS FORKLESS. This runs on every pass, which on the default interval
# is 2,880 times a day to start one process; the state file is a dozen short
# lines and `read` is a builtin, so the quiet answer costs no process at all.
check_update() {
  local now="$1" k v last=0 latest="" st="" every
  [ "${MUXTOPUS_UPDATE_MODE:-notify}" = off ] && return 0
  every="${MUXTOPUS_UPDATE_EVERY:-24}"
  case "$every" in ''|*[!0-9]*) every=24 ;; esac
  if [ -f "$UPDATE_STATE" ]; then
    while IFS='=' read -r k v; do
      case "$k" in
        CHECKED_AT) last="$v" ;;
        LATEST)     latest="$v" ;;
        STATE)      st="$v" ;;
      esac
    done < "$UPDATE_STATE"
  fi
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $(( now - last )) -ge $(( every * 3600 )) ] && [ -x "$SCRIPT_DIR/mux-update.sh" ]; then
    # Bounded and detached from this pass's outcome: a release check that
    # hangs on a captive-portal network must not hold up the thing that
    # restarts limited windows. Its own log says what happened.
    timeout 60 "$SCRIPT_DIR/mux-update.sh" ${MUX_PROFILE:+--profile "$MUX_PROFILE"} \
      --check --quiet >/dev/null 2>&1
    latest=""; st=""
    if [ -f "$UPDATE_STATE" ]; then
      while IFS='=' read -r k v; do
        case "$k" in LATEST) latest="$v" ;; STATE) st="$v" ;; esac
      done < "$UPDATE_STATE"
    fi
  fi
  case "$st" in available|staged) ;; *) return 0 ;; esac
  [ -n "$latest" ] || return 0
  # ONCE PER VERSION, EVER: the fingerprint is the version, so the dedupe
  # ledger that stops a waiting prompt being told twice a minute is the same
  # one that stops "<new> is out" arriving every day until it is installed.
  # No "cleared" message either -- `update` is not a registered family, so
  # installing it simply ends the story rather than announcing a non-event.
  notify_on "${MUXTOPUS_NOTIFY_UPDATE:-off}" || return 0
  [ "$NOTIFY_READY" = 1 ] || return 0
  local body
  body="$(timeout 20 "$SCRIPT_DIR/mux-update.sh" --status 2>/dev/null \
          | sed -n 's/^headline: //p')"
  notify_event "update:$latest" "$latest" "muxtopus $latest is out" \
    "${body:-installed: $(cat "$MUXTOPUS_DIR/VERSION" 2>/dev/null)}. Update it from the dashboard: esc ▸ Settings ▸ Updates."
  return 0
}

# One line of proof that this is running, and an hourly one in the log.
heartbeat() {
  local sessions="${1:-0}" now pending=0 last=0
  now="$(date +%s)"
  pending="$(awk -F'\t' '$2=="waiting"||$2=="blocked"||$2=="stalled"||$2=="held"{n++} END{print n+0}' \
             "$SCHED_WHY" 2>/dev/null)"
  printf '%s\t%s\t%s\t%s\n' "$now" "${sessions:-0}" "${pending:-0}" "$INTERVAL" > "$HEARTBEAT"
  [ "${HEARTBEAT_LOG_MIN:-0}" -gt 0 ] 2>/dev/null || return 0
  [ -f "$HEARTBEAT.log" ] && read -r last < "$HEARTBEAT.log" 2>/dev/null
  if [ $(( now - ${last:-0} )) -ge $(( HEARTBEAT_LOG_MIN * 60 )) ]; then
    printf '%s\n' "$now" > "$HEARTBEAT.log"
    log "alive: ${sessions:-0} session(s), ${pending:-0} pending schedule(s), polling every ${INTERVAL}s"
  fi
  return 0
}

# ---------------------------------------------------------- the snapshot
# The launch flags a claude process was started with, from its own command
# line: model <TAB> effort <TAB> permission-mode, each empty when absent.
# /proc is the truth about what RAN -- a scheduled window's `--model fable
# --effort high --permission-mode bypassPermissions` sits there verbatim --
# and the schedule entry is the fallback for a process whose argv was
# rewritten. Empty for a window opened by hand as bare `claude`, which is
# right: it comes back the same way.
snap_flags_of_pid() {
  local pid="$1" a prev="" model="" effort="" pmode=""
  if [ -n "$pid" ] && [ -r "$PROC/$pid/cmdline" ]; then
    while IFS= read -r -d '' a; do
      case "$prev" in
        --model) model="$a" ;;
        --effort) effort="$a" ;;
        --permission-mode) pmode="$a" ;;
      esac
      case "$a" in
        --model=*) model="${a#*=}" ;;
        --effort=*) effort="${a#*=}" ;;
        --permission-mode=*) pmode="${a#*=}" ;;
      esac
      prev="$a"
    done < "$PROC/$pid/cmdline"
  fi
  printf '%s\t%s\t%s' "$model" "$effort" "$pmode"
}

# One field, tabs and newlines out, `-` for nothing: a row is one line.
snap_cell() {
  local v="${1//$'\t'/ }"; v="${v//$'\n'/ }"
  printf '%s' "${v:--}"
}

# Write the snapshot, or freeze it. Called once per pass after the session
# loop (which filled SNAP_SID / SNAP_PID / SNAP_CWD by pane) and after the
# tree was brought up to date, so parents are current. One tmux fork.
declare -A SNAP_SID=() SNAP_PID=() SNAP_CWD=()
snapshot_windows() {
  local now="$1" wid idx name path pane sid pid cwd parent src model effort pmode f
  if ! mux_tmux has-session -t "=$MUX_TMUX" 2>/dev/null; then
    snapshot_freeze "$now"
    return 0
  fi
  # The loss alert's family was looked at this pass: with the session here
  # the key is not raised, so a frozen loss is "cleared" on the phone.
  NOTIFY_FAM[server]=1
  printf '#seen\t%s\n' "$now" > "$SNAPSHOT.tmp"
  while IFS=$'\t' read -r wid idx name path pane; do
    [ -n "$wid" ] || continue
    sid="${SNAP_SID[$pane]-}"; pid="${SNAP_PID[$pane]-}"; cwd="${SNAP_CWD[$pane]-}"
    [ -n "$cwd" ] || cwd="$path"
    parent=""; src=""
    if [ -f "$TREE" ]; then
      parent="$(awk -F'\t' -v w="$wid" '$3==w{print $2; exit}' "$TREE")"
      src="$(awk -F'\t' -v w="$wid" '$3==w{print $6; exit}' "$TREE")"
    fi
    model=""; effort=""; pmode=""
    if [ -n "$pid" ]; then
      IFS=$'\t' read -r model effort pmode < <(snap_flags_of_pid "$pid"; printf '\n')
    fi
    f="$SCHEDULES/$src"
    if [ -n "$src" ] && [ -f "$f" ]; then
      [ -n "$model" ] || model="$(sched_field "$f" model)"
      [ -n "$effort" ] || effort="$(sched_field "$f" effort)"
      [ -n "$pmode" ] || pmode="$(sched_perm_canon "$(sched_field "$f" permission-mode)" 2>/dev/null)"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$wid" "$idx" "$(snap_cell "$name")" "$(snap_cell "$cwd")" "$pane" \
      "$(snap_cell "$sid")" "$(snap_cell "$parent")" "$(snap_cell "$model")" \
      "$(snap_cell "$effort")" "$(snap_cell "$pmode")" "$(snap_cell "$src")" \
      "$(snap_cell "$pid")" >> "$SNAPSHOT.tmp"
  done < <(mux_tmux list-windows -t "=$MUX_TMUX" \
             -F $'#{window_id}\t#{window_index}\t#{window_name}\t#{pane_current_path}\t#{pane_id}' 2>/dev/null)
  mv "$SNAPSHOT.tmp" "$SNAPSHOT"
  return 0
}

# THE CRUX. No session: the live snapshot becomes windows.last.tsv, once,
# with the time it was noticed and the time the session was last seen; one
# log line; one alert through the ordinary path, keyed on the last-seen
# time, so the phone hears it once per loss and not every thirty seconds
# (and hears "cleared" when a session is back). A daemon restart re-sends
# nothing: sent.tsv remembers the key. Under WATCHDOG_RESTORE=auto the
# daemon also brings the session back itself, through muxtopus -d, which
# restores under the same setting. A dry run freezes nothing.
snapshot_freeze() {
  local now="$1" seen="" lost="" k
  NOTIFY_FAM[server]=1
  [ "$DRY" = 1 ] && return 0
  if [ -f "$SNAPSHOT" ]; then
    seen="$(awk -F'\t' '$1=="#seen"{print $2; exit}' "$SNAPSHOT")"
    { printf '#lost\t%s\t%s\n' "$now" "${seen:-$now}"; grep -v '^#' "$SNAPSHOT"; } > "$SNAPSHOT_LAST.tmp"
    mv "$SNAPSHOT_LAST.tmp" "$SNAPSHOT_LAST"
    rm -f "$SNAPSHOT"
    k="$(grep -vc '^#' "$SNAPSHOT_LAST")"
    log "tmux session '$MUX_TMUX' is gone: froze $k window(s) last seen $(date -d "@${seen:-$now}" '+%Y-%m-%d %H:%M:%S') into windows.last.tsv -- \`muxtopus --restore\` puts them back"
    if [ "${WATCHDOG_RESTORE:-ask}" = auto ]; then
      log "WATCHDOG_RESTORE=auto: relaunching muxtopus -d for $MUX_LABEL"
      "$WD_SRC/muxtopus" ${MUX_PROFILE:+--profile "$MUX_PROFILE"} -d -n >> "$LOG" 2>&1 \
        || log "muxtopus -d failed (exit $?); restore by hand: muxtopus --restore"
    fi
  fi
  if [ -f "$SNAPSHOT_LAST" ]; then
    IFS=$'\t' read -r _ lost seen < "$SNAPSHOT_LAST"
    k="$(grep -vc '^#' "$SNAPSHOT_LAST")"
    notify_alert "server:lost" "${seen:-0}" "${MUXTOPUS_NOTIFY_SESSION:-on}" \
      "tmux session '$MUX_TMUX' lost" \
      "$k window(s) last seen $(date -d "@${seen:-0}" '+%H:%M'); frozen at $(date -d "@${lost:-0}" '+%H:%M'). \`muxtopus\` offers to restore them; \`muxtopus --restore\` does it."
  fi
  return 0
}

# ----------------------------------------------------------- notifications
# TELL THE PHONE, ONCE PER CHANGE. docs/notifications.md.
#
# Four events -- waiting, questions, trouble, done -- each behind its own
# MUXTOPUS_NOTIFY_* switch, sent through claude-notify.sh. A pass republishes
# every fact; a message is sent only when a KEY's fingerprint differs from the
# one in sent.tsv, and a key whose condition ended is dropped, so the next
# occurrence fires again. A restart re-reads the file and re-sends nothing.
#
# A KEY IS ONLY DROPPED BY A FAMILY THAT WAS LOOKED AT. check_schedules skips
# whole passes (watchdog off), and the questions scan runs only when a file
# changed; a key nobody re-evaluated is not a condition that ended.
#
#   sent.tsv      key <TAB> fingerprint <TAB> sent-at <TAB> message_id
#   prompts.tsv   pane <TAB> prompt sha <TAB> first seen   (every pass, always)
#   blocked.tsv   entry <TAB> blocked since                (the "faked clock")
#   questions.sig what the QUESTIONS files looked like when last scanned
#   baseline      absent until the first configured pass, which records the
#                 done/ and QUESTIONS files that already exist instead of
#                 announcing a history nobody asked about
#   clear.tsv     key <TAB> title, for every ALERT that was actually sent: when
#                 its key ends, one "cleared: <title>" goes out and the row goes
#                 (§1b -- an alert that was switched off, or muted, and so
#                 never reached the phone is not "cleared" either... except a
#                 muted one IS in here: see notify_alert)
#   panes.tsv     pane <TAB> window name <TAB> passes missing -- every pane that
#                 carried a session of this account, for `session lost`
NOTIFY_DIR="$STATE_DIR/notify"
NOTIFY_SENT="$NOTIFY_DIR/sent.tsv"
NOTIFY_PROMPTS="$NOTIFY_DIR/prompts.tsv"
NOTIFY_BLOCKED="$NOTIFY_DIR/blocked.tsv"
NOTIFY_QSIG="$NOTIFY_DIR/questions.sig"
NOTIFY_BASELINE="$NOTIFY_DIR/baseline"
NOTIFY_CLEAR="$NOTIFY_DIR/clear.tsv"
NOTIFY_PANES="$NOTIFY_DIR/panes.tsv"
NOTIFY_CONF="${CLAUDE_NOTIFY_CONF:-$HOME/.config/claude-notify.conf}"
declare -A NOTIFY_HAVE=() NOTIFY_ALIVE=() NOTIFY_FAM=() NOTIFY_PROMPT_PREV=()
# The alerts' per-pass facts, filled by the session loop from what it already
# captured (no extra fork): panes that carry a session, auth errors on screen,
# limit banners by budget.
declare -A NOTIFY_CLEARS=() NOTIFY_PANES_NOW=() NOTIFY_BANNER=()
NOTIFY_AUTH_SEEN=""
NOTIFY_READY=0; NOTIFY_BACKEND=""; NOTIFY_PROMPT_ROWS=""

notify_on() { [ "${1:-on}" = on ]; }

# The alerts' look at one captured pane (see the session loop). The last 15
# lines only: what is on screen NOW, not a scrolled-up quote of it.
NOTIFY_AUTH_RE='^[[:space:]⎿●]*(API Error: 401|Invalid API key|OAuth token has expired|Please run /login|Select login method|Log in with your Claude)'
NOTIFY_BANNER_RE="hit your ([A-Za-z0-9.-]+) limit"
notify_scan_alerts() {
  local text="$1" name="$2" st="$3" reset="$4" line kind r
  local -a L=()
  mapfile -t L <<<"$text"
  local n=${#L[@]} i=$(( ${#L[@]} > 15 ? ${#L[@]} - 15 : 0 ))
  for (( ; i < n; i++ )); do
    line="${L[$i]}"
    if [ -z "$NOTIFY_AUTH_SEEN" ] && [[ "$line" =~ $NOTIFY_AUTH_RE ]]; then
      NOTIFY_AUTH_SEEN="$name shows: ${BASH_REMATCH[1]}"
    fi
    if [[ "$line" =~ $NOTIFY_BANNER_RE ]]; then
      kind="${BASH_REMATCH[1],,}"
      case "$kind" in session) kind=session ;; weekly|week) kind=week ;; *) kind=model ;; esac
      r=""; [[ "$line" =~ resets\ ([^·]*[^·[:space:]]) ]] && r="${BASH_REMATCH[1]}"
      [ "$kind" = session ] && [ -n "$reset" ] && [ "$reset" != - ] && r="$reset"
      [ -n "${NOTIFY_BANNER[$kind]-}" ] || NOTIFY_BANNER[$kind]="$r"
    fi
  done
  return 0
}
# May the phone answer? Only Telegram has buttons that come back, and the
# account's own switch says whether they are offered and obeyed at all.
notify_inbound() { [ "$NOTIFY_BACKEND" = telegram ] && notify_on "$MUXTOPUS_NOTIFY_INBOUND"; }

# Once per pass. The prompt ledger is read whatever the phone's configuration:
# `waiting` is a state this file publishes, not only a message it sends.
notify_begin() {
  local line k fp at mid pane sha since
  NOTIFY_HAVE=(); NOTIFY_ALIVE=(); NOTIFY_FAM=(); NOTIFY_PROMPT_PREV=()
  NOTIFY_CLEARS=(); NOTIFY_PANES_NOW=(); NOTIFY_BANNER=(); NOTIFY_AUTH_SEEN=""
  NOTIFY_READY=0; NOTIFY_BACKEND=""; NOTIFY_PROMPT_ROWS=""; SCHED_RAN=""
  mkdir -p "$NOTIFY_DIR"
  if [ -f "$NOTIFY_PROMPTS" ]; then
    while IFS=$'\t' read -r pane sha since; do
      [ -n "$pane" ] && NOTIFY_PROMPT_PREV[$pane]="$sha"$'\t'"$since"
    done < "$NOTIFY_PROMPTS"
  fi
  [ "$DRY" = 1 ] && return 0
  [ -f "$NOTIFY_CONF" ] || return 0
  # The backend, read with builtins: this runs every pass and forks nothing.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      BACKEND=*) line="${line#BACKEND=}"; line="${line%%#*}"
                 line="${line//\"/}"; line="${line//\'/}"; NOTIFY_BACKEND="${line// /}" ;;
    esac
  done < "$NOTIFY_CONF"
  [ -n "$NOTIFY_BACKEND" ] || return 0
  NOTIFY_READY=1
  if [ -f "$NOTIFY_SENT" ]; then
    while IFS=$'\t' read -r k fp at mid; do
      [ -n "$k" ] && NOTIFY_HAVE[$k]="$fp"$'\t'"$at"$'\t'"$mid"
    done < "$NOTIFY_SENT"
  fi
  if [ -f "$NOTIFY_CLEAR" ]; then
    while IFS=$'\t' read -r k fp; do
      [ -n "$k" ] && NOTIFY_CLEARS[$k]="$fp"
    done < "$NOTIFY_CLEAR"
  fi
  return 0
}

# Is this key's condition new or changed? Marks it alive either way; 0 means
# "send". Split from the send so a caller builds a body only when it is needed.
notify_would() {
  local key="$1" fp="$2" have
  NOTIFY_ALIVE[$key]=1
  [ "$NOTIFY_READY" = 1 ] || return 1
  have="${NOTIFY_HAVE[$key]-}"
  [ -n "$have" ] && [ "${have%%$'\t'*}" = "$fp" ] && return 1
  return 0
}

# Record without sending: a baseline, a switch that is off for a history-like
# event, a fork set that only shrank.
notify_record() {
  NOTIFY_ALIVE[$1]=1
  [ "$NOTIFY_READY" = 1 ] || return 0
  NOTIFY_HAVE[$1]="$2"$'\t'"$(date +%s)"$'\t'"${3:-}"
}

# One message. Every title leads with the account, so two accounts are told
# apart on one phone. Prints nothing; logs one line.
notify_send() {
  local key="$1" fp="$2" title="$3" body="$4" buttons="${5:-}" mid
  mid="$("$SCRIPT_DIR/claude-notify.sh" ${buttons:+--buttons "$buttons"} \
          "$MUX_LABEL · $title" "$body" 2>/dev/null | tail -1)"
  case "$mid" in *[!0-9]*) mid="" ;; esac
  [ -n "$key" ] && notify_record "$key" "$fp" "$mid"
  log "notify: ${key:-(no key)} -- $title"
  return 0
}

notify_event() {
  notify_would "$1" "$2" || return 1
  notify_send "$@"
}

# WAITING: a pane at a prompt on two consecutive passes. Called from the
# session loop with prompt_scan's globals set.
notify_waiting() {
  local pane="$1" name="$2" since="$3" body
  notify_on "$MUXTOPUS_NOTIFY_WAITING" || return 0
  notify_would "waiting:$pane" "$PROMPT_SHA" || return 0
  body="at a prompt since $(date -d "@$since" '+%H:%M'): $PROMPT_Q"
  if notify_on "$MUXTOPUS_NOTIFY_PANE_TEXT"; then
    body+=$'\n\n'"$PROMPT_BOX"
  fi
  if notify_inbound; then
    # WITH BUTTONS: muxtelegram issues the pending ids (retiring any older
    # message for this pane) and sends. Yes only for a plain yes; More only
    # when pane text may leave the machine.
    local mid more=0
    notify_on "$MUXTOPUS_NOTIFY_PANE_TEXT" && more=1
    mid="$("$MUX_PYTHON" "$SCRIPT_DIR/muxtelegram.py" prompt-message ${MUX_PROFILE:+--profile "$MUX_PROFILE"} \
            --pane "$pane" --sha "$PROMPT_SHA" --yes "$PROMPT_YES" --more "$more" \
            --title "$MUX_LABEL · needs you: $name" --body "$body" 2>/dev/null)"
    case "$mid" in ''|*[!0-9]*) mid="" ;; esac
    notify_record "waiting:$pane" "$PROMPT_SHA" "$mid"
    log "notify: waiting:$pane -- needs you: $name (buttons${mid:+, message $mid})"
    return 0
  fi
  notify_send "waiting:$pane" "$PROMPT_SHA" "needs you: $name" "$body"
}

# FROM THE SCHEDULE VERDICTS: stalled (an ALERT, its own switch -- it clears),
# and, as TROUBLE, error and blocked for longer than
# MUXTOPUS_NOTIFY_BLOCKED_AFTER minutes. Plain blocked is ordinary waiting.
notify_schedules() {
  [ "${SCHED_RAN:-}" = 1 ] || return 0
  local b verdict why when now since after f st
  local -A since_of=()
  now="$(date +%s)"
  NOTIFY_FAM[stalled]=1; NOTIFY_FAM[blocked]=1; NOTIFY_FAM[error]=1
  if [ -f "$NOTIFY_BLOCKED" ]; then
    while IFS=$'\t' read -r b since; do [ -n "$b" ] && since_of[$b]="$since"; done < "$NOTIFY_BLOCKED"
  fi
  after="${MUXTOPUS_NOTIFY_BLOCKED_AFTER:-120}"
  case "$after" in ''|*[!0-9]*) after=120 ;; esac
  : > "$NOTIFY_BLOCKED.tmp"
  while IFS=$'\t' read -r b verdict why when; do
    case "$verdict" in
      stalled)
        notify_alert "stalled:$b" stalled "${MUXTOPUS_NOTIFY_STALLED:-on}" "stalled: $b" "$why" ;;
      blocked)
        since="${since_of[$b]:-$now}"
        printf '%s\t%s\n' "$b" "$since" >> "$NOTIFY_BLOCKED.tmp"
        if [ "$after" -gt 0 ] && [ $(( now - since )) -ge $(( after * 60 )) ] \
           && notify_on "$MUXTOPUS_NOTIFY_TROUBLE"; then
          notify_event "blocked:$b" blocked "blocked $(dur_hm $(( now - since ))): $b" "$why"
        fi ;;
    esac
  done < "$SCHED_WHY"
  mv "$NOTIFY_BLOCKED.tmp" "$NOTIFY_BLOCKED"
  # An entry marked error is a launch that failed; the log carries why.
  notify_on "$MUXTOPUS_NOTIFY_TROUBLE" || return 0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    st="$(sched_field "$f" status)"
    [ "$st" = error ] || continue
    b="${f##*/}"
    notify_would "error:$b" error || continue
    why="$(grep -F "schedule $b:" "$LOG" 2>/dev/null | tail -1)"
    notify_send "error:$b" error "launch failed: $b" "${why:-marked status: error}"
  done < <(grep -l '^status: error' "$SCHEDULES"/*.md 2>/dev/null)
  return 0
}

# DONE: a handover that appeared in done/ -- its gist, and what it released.
notify_done() {
  local f b slug gist rel first="" dep g
  NOTIFY_FAM[done]=1
  [ -f "$NOTIFY_BASELINE" ] || first=1
  for f in "$HANDOVERS"/done/STATUS-*.md; do
    [ -f "$f" ] || continue
    b="${f##*/}"
    notify_would "done:$b" done || continue
    # A history, not a condition: recorded even while the switch is off, so
    # turning it on does not announce every lane that ever finished.
    if [ -n "$first" ] || ! notify_on "$MUXTOPUS_NOTIFY_DONE"; then
      notify_record "done:$b" done; continue
    fi
    slug="${b#STATUS-}"; slug="${slug%.md}"
    slug="$(sed -E 's/-[0-9]{8}-[0-9]{6}$//' <<<"$slug")"
    # The gist: the first line that is not a heading, a fence, a rule or a
    # table row -- the rule muxhandovers.summarise uses, in its minimum.
    gist="$(awk '/^[[:space:]]*$/{next} /^#/{if(!t){t=$0; sub(/^#+[[:space:]]*/,"",t)}; next}
                 /^(```|---|\*\*\*|\|)/{next} {print; exit}' "$f")"
    [ -n "$gist" ] || gist="$(awk 'NF{sub(/^#+[[:space:]]*/,""); print; exit}' "$f")"
    rel=""
    for g in "$SCHEDULES"/*.md; do
      [ -f "$g" ] || continue
      case "$g" in */README.md) continue ;; esac
      dep="$(sched_field "$g" after)"
      [ -n "$dep" ] || continue
      sched_after_deps "$dep" | grep -qxF "$slug" || continue
      rel+=$'\n'"  ${g##*/}: $(sched_field "$g" status)"
      rel+="$(awk -F'\t' -v b="${g##*/}" '$1==b{print " -- " $3}' "$SCHED_WHY" 2>/dev/null)"
    done
    notify_send "done:$b" done "done: $slug" "${gist:0:500}${rel:+$'\n\n'released:$rel}"
  done
  return 0
}

# QUESTIONS: an unanswered QUESTIONS file, or new forks in one -- both folders.
# The reading is muxtelegram.py's (muxhandovers' when it lands), and it runs
# only when some file's name, mtime or size changed.
notify_questions() {
  local legacy="${MUXTOPUS_QUESTIONS_DIR:-$HOME/.code/theprototype-app/core/plans}"
  local sig rows path slug ids have prev new id n shown summary="" first=""
  sig="$(stat -c '%n %Y %s' "$HANDOVERS"/QUESTIONS-*.md "$legacy"/QUESTIONS-*.md 2>/dev/null)"
  [ -f "$NOTIFY_BASELINE" ] || first=1
  if [ -z "$first" ] && [ -f "$NOTIFY_QSIG" ] && [ "$sig" = "$(cat "$NOTIFY_QSIG")" ]; then
    return 0
  fi
  rows="$("$MUX_PYTHON" "$SCRIPT_DIR/muxtelegram.py" questions ${MUX_PROFILE:+--profile "$MUX_PROFILE"} 2>/dev/null)" \
    || return 0
  NOTIFY_FAM[questions]=1
  while IFS=$'\t' read -r path slug ids; do
    [ -n "$path" ] || continue
    ids="${ids:-file}"
    notify_would "questions:$path" "$ids" || continue
    have="${NOTIFY_HAVE[questions:$path]-}"; prev=""
    [ -n "$have" ] && prev=",${have%%$'\t'*},"
    new=()
    for id in ${ids//,/ }; do
      case "$prev" in *",$id,"*) ;; *) new+=("$id") ;; esac
    done
    if [ -n "$first" ]; then
      summary+="${summary:+, }$slug"
      notify_record "questions:$path" "$ids"; continue
    fi
    # Only shrank (a fork was answered), or the switch is off: record quietly.
    if [ "${#new[@]}" = 0 ] || ! notify_on "$MUXTOPUS_NOTIFY_QUESTIONS"; then
      notify_record "questions:$path" "$ids"; continue
    fi
    n="${#new[@]}"; [ "$ids" = file ] && n=0
    if [ "$n" = 0 ]; then
      notify_send "questions:$path" "$ids" "questions: $slug" \
        "an unanswered QUESTIONS file, no forks could be read -- open it: $path"
      continue
    fi
    notify_send "questions:$path" "$ids" "questions: $slug" \
      "$n new unanswered fork(s) in $path$([ "$n" -gt 8 ] && printf '\nshowing 8; %d more -- open the dashboard' $(( n - 8 )))"
    shown=0
    for id in "${new[@]}"; do
      shown=$(( shown + 1 )); [ "$shown" -le 8 ] || break
      # WITH BUTTONS when the phone may answer: (a) (b) … and ✎ type, from
      # muxtelegram, which also knows the fork's message when it is replied to.
      if notify_inbound && "$MUX_PYTHON" "$SCRIPT_DIR/muxtelegram.py" fork-message \
           ${MUX_PROFILE:+--profile "$MUX_PROFILE"} --path "$path" --fork "$id" \
           --title "$MUX_LABEL · $slug · fork $shown/$n" >/dev/null 2>&1; then
        log "notify: fork $id of $slug (buttons)"
        continue
      fi
      notify_send "" "" "$slug · fork $shown/$n" \
        "$(mux_json -r --arg p "$path" --arg i "$id" 'select(.path==$p) | .forks[] | select(.id==$i) | .text' <<<"$rows")"
    done
  done < <(mux_json -r '[.path, .slug, (.forks | map(.id) | join(","))] | @tsv' <<<"$rows")
  if [ -n "$first" ] && [ -n "$summary" ] && notify_on "$MUXTOPUS_NOTIFY_QUESTIONS" && [ "$NOTIFY_READY" = 1 ]; then
    notify_send "" "" "questions waiting" "unanswered QUESTIONS files: $summary"
  fi
  printf '%s' "$sig" > "$NOTIFY_QSIG"
  return 0
}

# ------------------------------------------------------------------ alerts
# THE CONDITIONS WHERE EVERY LANE SILENTLY STOPS. docs/notifications.md
# §1b. Each is an ALERT: told once when it starts (the dedupe above), told once
# more as "cleared" when it ends, and behind a switch of its own:
#
#   session   MUXTOPUS_NOTIFY_SESSION      on   a pane lost its claude session
#   auth      MUXTOPUS_NOTIFY_AUTH         on   the account is not logged in
#   limit     MUXTOPUS_NOTIFY_LIMIT        on   a budget is AT its limit
#             MUXTOPUS_NOTIFY_LIMIT_BANDS  off  ...or past SOFT_PCT / HARD_PCT
#   stalled   MUXTOPUS_NOTIFY_STALLED      on   an entry cannot be judged
#   stranded  MUXTOPUS_NOTIFY_STRANDED     on   nothing will resume a lane
#
# NOTHING HERE RE-DERIVES A STATE. The session loop publishes status.tsv and,
# on the way past, notes what these need from the text it already captured
# (NOTIFY_PANES_NOW, NOTIFY_AUTH_SEEN, NOTIFY_BANNER); the budgets come from
# usage.tsv, stalled from sched-why.tsv, stranded from the loop's own verdict.

# One alert. SWITCH off: the key is remembered as `quiet` -- it does not send,
# it will not "clear", and switching it on while the condition lasts tells it
# then (the fingerprint differs). On: notify_event, so the dedupe and the
# /mute rule are the ones every other event has -- a muted alert is RECORDED
# as sent, and so is its "cleared" (claude-notify.sh drops that too while the
# mute lasts), and /unmute is not a flood.
notify_alert() {
  local key="$1" fp="$2" sw="$3" title="$4" body="$5"
  if ! notify_on "$sw"; then
    notify_would "$key" quiet && notify_record "$key" quiet
    unset 'NOTIFY_CLEARS[$key]'
    return 0
  fi
  notify_event "$key" "$fp" "$title" "$body" || return 0
  NOTIFY_CLEARS[$key]="$title"
  return 0
}

# SESSION LOST: a pane that carried a session of this account last pass and
# does not now, while tmux still has the pane. The loop only lists sessions
# whose process is alive, so this is "the process died" and "the pane is no
# longer claude" and "the id vanished from status.tsv" in one test. TWO passes,
# like waiting: a claude restarted in the same pane is not news. Costs one
# tmux fork, and only on a pass where some known pane is missing.
notify_sessions() {
  local pane name miss cmd dead rows="" asked=""
  local -A prev=() live=()
  if [ -f "$NOTIFY_PANES" ]; then
    while IFS=$'\t' read -r pane name miss; do
      [ -n "$pane" ] && prev[$pane]="$name"$'\t'"${miss:-0}"
    done < "$NOTIFY_PANES"
  fi
  for pane in "${!NOTIFY_PANES_NOW[@]}"; do
    rows+="$pane"$'\t'"${NOTIFY_PANES_NOW[$pane]}"$'\t'0$'\n'
  done
  for pane in "${!prev[@]}"; do
    [ -n "${NOTIFY_PANES_NOW[$pane]+x}" ] && continue
    if [ -z "$asked" ]; then
      asked=1
      while IFS=$'\t' read -r name cmd dead; do
        [ -n "$name" ] && live[$name]="$cmd"$'\t'"$dead"
      done < <(mux_tmux list-panes -a -F $'#{pane_id}\t#{pane_current_command}\t#{pane_dead}' 2>/dev/null)
    fi
    # Gone from tmux too: the window was closed, and the key (if any) ends.
    [ -n "${live[$pane]+x}" ] || continue
    cmd="${live[$pane]%%$'\t'*}"; dead="${live[$pane]#*$'\t'}"
    name="${prev[$pane]%%$'\t'*}"; miss="${prev[$pane]#*$'\t'}"
    case "$miss" in ''|*[!0-9]*) miss=0 ;; esac
    miss=$(( miss + 1 ))
    rows+="$pane"$'\t'"$name"$'\t'"$miss"$'\n'
    if [ "$miss" -ge 2 ]; then
      if [ "$dead" = 1 ]; then cmd="nothing (the pane is dead)"; else cmd="${cmd:-?}"; fi
      notify_alert "session:$pane" gone "${MUXTOPUS_NOTIFY_SESSION:-on}" "session lost: $name" \
        "the claude session in $name ($pane) has ended, but its window is still open -- the pane now runs $cmd. Nothing will resume it by itself."
    else
      # One pass missing: not news yet, but an alert already out stays out.
      [ -n "${NOTIFY_HAVE[session:$pane]-}" ] && NOTIFY_ALIVE[session:$pane]=1
    fi
  done
  NOTIFY_FAM[session]=1
  [ "$DRY" = 1 ] || printf '%s' "$rows" > "$NOTIFY_PANES"
  return 0
}

# LOGGED OUT. Three witnesses, any one enough, all named in the body: the
# /usage probe stopped on the login screen (claude-usage.sh's usage.fail, newer
# than the last good reading), the credentials file a login writes is gone
# from an account that has read its budget before, or an idle pane shows an
# auth error or the login screen (NOTIFY_AUTH_SEEN, from the loop).
notify_auth() {
  local why="" fat freason cat
  local fail="$STATE_DIR/usage.fail"
  if [ -f "$fail" ]; then
    IFS=$'\t' read -r fat freason < "$fail"
    cat="$(usage_val at)"
    case "$fat" in ''|*[!0-9]*) fat=0 ;; esac
    case "$cat" in ''|*[!0-9]*) cat=0 ;; esac
    if [ "$fat" -gt "$cat" ] && [[ "$freason" == *"not logged in"* ]]; then
      why+=$'\n'"· the /usage probe found the login screen ($(date -d "@$fat" '+%H:%M'))"
    fi
  fi
  if [ -f "$USAGE" ] && [ ! -f "$MUX_CONFIG_DIR/.credentials.json" ]; then
    why+=$'\n'"· $MUX_CONFIG_DIR/.credentials.json is gone"
  fi
  [ -n "$NOTIFY_AUTH_SEEN" ] && why+=$'\n'"· $NOTIFY_AUTH_SEEN"
  NOTIFY_FAM[auth]=1
  [ -n "$why" ] || return 0
  notify_alert "auth:account" lost "${MUXTOPUS_NOTIFY_AUTH:-on}" "logged out" \
    "this account is not authenticated -- every lane on it stops at its next turn.$why"$'\n\n'"log in again: CLAUDE_CONFIG_DIR=$MUX_CONFIG_DIR claude, then /login"
}

# LIMITS. Per budget -- session, week, the model's week -- a band: 0 under
# SOFT_PCT, 1 soft, 2 hard, 3 at the limit (a reading of 100%, or a limit
# BANNER in some pane, which beats any reading). Band 3 is MUXTOPUS_NOTIFY_LIMIT;
# 1 and 2 are MUXTOPUS_NOTIFY_LIMIT_BANDS. A band that only FELL is recorded
# quietly; back under SOFT_PCT the key ends, and "cleared" says so. A reading
# older than WATCHDOG_USAGE_STALE is not looked at (the key neither fires nor
# ends) -- the same rule the scheduler holds its gate to.
notify_limits() {
  local at now fresh=0 b pct band have label reset sw title body
  at="$(usage_val at)"; now="$(date +%s)"
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ "$at" -gt 0 ] && [ $(( now - at )) -le $(( USAGE_STALE * 60 )) ] && fresh=1
  for b in session week model; do
    case "$b" in
      session) pct="$(usage_val session_pct)"; reset="$(usage_val session_reset)"
               label="session budget" ;;
      week)    pct="$(usage_val week_pct)"; reset="$(usage_val week_reset)"
               label="weekly budget (all models)" ;;
      model)   pct="$(usage_val model_pct)"; reset="$(usage_val model_reset)"
               label="$(usage_val model)"; label="${label:-model} weekly budget" ;;
    esac
    pct="${pct%%.*}"; case "$pct" in ''|*[!0-9]*) pct="" ;; esac
    band=0
    # No 5-hour limit: a session band cannot exist, so a fresh reading ENDS
    # any session key (one "cleared" if one was said) instead of keeping it
    # alive as "not looked at". The 5-hour limit going or coming is told by
    # claude-usage.sh itself, once.
    if [ "$b" = session ] && [ -z "${NOTIFY_BANNER[$b]+x}" ] && [ "$fresh" = 1 ] \
       && usage_no_session; then
      continue
    fi
    if [ -n "${NOTIFY_BANNER[$b]+x}" ]; then
      band=3; [ -n "${NOTIFY_BANNER[$b]}" ] && reset="${NOTIFY_BANNER[$b]}"
    elif [ "$fresh" = 1 ] && [ -n "$pct" ]; then
      [ "$pct" -ge "$SOFT_PCT" ] && band=1
      [ "$pct" -ge "$HARD_PCT" ] && band=2
      [ "$pct" -ge 100 ] && band=3
    else
      # Not looked at: whatever was said stays said.
      [ -n "${NOTIFY_HAVE[limit:$b]-}" ] && NOTIFY_ALIVE[limit:$b]=1
      continue
    fi
    [ "$band" = 0 ] && continue
    have="${NOTIFY_HAVE[limit:$b]-}"; have="${have%%$'\t'*}"
    if [[ "$have" == [123] ]] && [ "$band" -lt "$have" ]; then
      notify_record "limit:$b" "$band"; continue
    fi
    if [ "$band" = 3 ]; then
      sw="${MUXTOPUS_NOTIFY_LIMIT:-on}"; title="limit hit: $label"
      body="the $label is at its limit${pct:+ ($pct% used)}${NOTIFY_BANNER[$b]+, and a window says so}. Resets ${reset:-(time unknown)}. The watchdog restarts limited windows after the reset."
    else
      sw="${MUXTOPUS_NOTIFY_LIMIT_BANDS:-off}"
      if [ "$band" = 2 ]; then title="hard band: $label $pct%"
      else title="soft band: $label $pct%"; fi
      body="the $label is at $pct% (soft $SOFT_PCT%, hard $HARD_PCT%). Resets ${reset:-(time unknown)}."
    fi
    notify_alert "limit:$b" "$band" "$sw" "$title" "$body"
  done
  [ "$fresh" = 1 ] && NOTIFY_FAM[limit]=1
  return 0
}

# End of pass: the prompt ledger, the baseline, and sent.tsv minus every key a
# looked-at family no longer raised -- an ALERT among them says "cleared".
notify_end() {
  local k
  [ "$DRY" = 1 ] || printf '%s' "$NOTIFY_PROMPT_ROWS" > "$NOTIFY_PROMPTS"
  [ "$NOTIFY_READY" = 1 ] || return 0
  : > "$NOTIFY_SENT.tmp"
  for k in "${!NOTIFY_HAVE[@]}"; do
    if [ -z "${NOTIFY_ALIVE[$k]-}" ] && [ -n "${NOTIFY_FAM[${k%%:*}]-}" ]; then
      log "notify: $k ended"
      # A prompt that left the screen takes its buttons with it: the message
      # says so, and a late press finds nothing to type.
      if [ -n "${NOTIFY_CLEARS[$k]-}" ]; then
        notify_send "" "" "cleared: ${NOTIFY_CLEARS[$k]}" "no longer the case ($(date +%H:%M))."
        unset 'NOTIFY_CLEARS[$k]'
      fi
      case "$k" in
        waiting:*)
          if notify_inbound && [[ "$NOTIFY_PROMPT_ROWS" != *"${k#waiting:}"$'\t'* ]]; then
            "$MUX_PYTHON" "$SCRIPT_DIR/muxtelegram.py" retire "prompt:${k#waiting:}" \
              "✓ answered at the machine ($(date +%H:%M))" >/dev/null 2>&1
          fi ;;
      esac
      continue
    fi
    printf '%s\t%s\n' "$k" "${NOTIFY_HAVE[$k]}" >> "$NOTIFY_SENT.tmp"
  done
  mv "$NOTIFY_SENT.tmp" "$NOTIFY_SENT"
  : > "$NOTIFY_CLEAR.tmp"
  for k in "${!NOTIFY_CLEARS[@]}"; do
    [ -n "${NOTIFY_HAVE[$k]-}" ] && printf '%s\t%s\n' "$k" "${NOTIFY_CLEARS[$k]}" >> "$NOTIFY_CLEAR.tmp"
  done
  mv "$NOTIFY_CLEAR.tmp" "$NOTIFY_CLEAR"
  [ -f "$NOTIFY_BASELINE" ] || date +%s > "$NOTIFY_BASELINE"
  # INBOUND, once a pass: the phone's presses and commands, for BOTH accounts
  # -- whichever daemon gets the shared lock first reads the bot (§3).
  notify_inbound && "$MUX_PYTHON" "$SCRIPT_DIR/muxtelegram.py" poll ${MUX_PROFILE:+--profile "$MUX_PROFILE"} >/dev/null 2>&1
  return 0
}

# ------------------------------------------------------------ the ledger
# Run muxstats' collector, at most every STATS_EVERY seconds.
#
# IT CAN NEVER FAIL A PASS, and that is the whole contract: counting tokens is
# a nicety, restarting a window that hit its limit at 4am is not, and a nicety
# that can take the daemon down is a bug. Every failure mode -- no python, no
# muxstats.py, a traceback, a hang -- ends in `return 0` and one log line.
# THE STAMP IS WRITTEN FIRST, before the run rather than after it: a collector
# that dies, or that the timeout kills, is then retried in five minutes rather
# than on the very next pass and every pass after that.
stats_collect() {
  local now="$1" at=0 rc=0
  # --dry-run prints what a pass WOULD do; reading new transcript bytes into
  # the ledger is a write, and a write is the one thing it promises not to be.
  [ "$DRY" = 1 ] && return 0
  [ -f "$SCRIPT_DIR/muxstats.py" ] || return 0
  command -v "$MUX_PYTHON" >/dev/null 2>&1 || return 0
  [ -f "$STATS_AT" ] && at="$(cat "$STATS_AT" 2>/dev/null)"
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ $(( now - at )) -ge "$STATS_EVERY" ] || return 0
  printf '%s\n' "$now" > "$STATS_AT"
  timeout "$STATS_TIMEOUT" "$MUX_PYTHON" "$SCRIPT_DIR/muxstats.py" \
    ${MUX_PROFILE:+--profile "$MUX_PROFILE"} collect \
    >/dev/null 2>"$STATS_ERR" || rc=$?
  if [ "$rc" != 0 ]; then
    log "stats collect failed (rc $rc): $(tail -1 "$STATS_ERR" 2>/dev/null). The ledger is unchanged; the next attempt is in ${STATS_EVERY}s."
  else
    rm -f "$STATS_ERR"
    # tokens-by-lane.jsonl: this ledger and every lane host's, by day, host
    # and lane (muxstats.py says how). MUXTOPUS_HOST_NAME names this machine
    # in it; its hostname otherwise.
    timeout "$STATS_TIMEOUT" "$MUX_PYTHON" "$SCRIPT_DIR/muxstats.py" \
      ${MUX_PROFILE:+--profile "$MUX_PROFILE"} tokens-by-lane ${MUXTOPUS_HOST_NAME:+--host-name "$MUXTOPUS_HOST_NAME"} \
      >/dev/null 2>"$STATS_ERR.tokens" && rm -f "$STATS_ERR.tokens" \
      || log "tokens-by-lane failed: $(tail -1 "$STATS_ERR.tokens" 2>/dev/null)"
  fi
  return 0
}

# ------------------------------------------------- reports to the parent
# WHAT THE ORCHESTRATOR IS TOLD (docs/watchdog.md, "Reports to the parent").
#
# Every state above is published, and a dashboard draws it -- for a human who
# is looking. MEASURED 2026-10-22, eight lanes unattended: three sat stalled
# 20-30 minutes, two finished lanes held their windows, and the window that
# had spawned all of them, an orchestrator that could have acted on one
# sentence, heard nothing until the owner asked it to look. The tree already
# records that window as each lane's PARENT. So once a pass, after the states
# and the schedules are judged, the problems are collected (report_collect)
# and each parent is typed ONE line naming its lanes' (report_deliver).
#
# WHAT IS A PROBLEM, and from what -- nothing here re-derives a state:
#   stalled   state stalled or stranded                      status.tsv
#   prompt    state waiting: a question nobody answers       status.tsv
#   limit     the reset passed WATCHDOG_STALL_MIN ago and it  status.tsv
#             still has not resumed (due, queued, resume due,
#             or limited after its prompt was already typed)
#   finished  state done, window still open (said once)      status.tsv
#   e2e       an e2e-slot has held a slot past               the process tree
#             WATCHDOG_REPORT_E2E_MIN
#   memory    entries held by the memory guard past           memory, sched-why.tsv
#             WATCHDOG_REPORT_MEM_MIN, told to the windows
#             they would open under
#
# ONE LINE PER PARENT PER PASS, not one per problem: an orchestrator reads a
# line as a turn, and five lines are five turns. Deduped per (kind, window)
# in $REPORTS, repeated at most every WATCHDOG_REPORT_REPEAT_MIN while it lasts.
#
# report_collect fills REPORT_ROWS, one problem a line:
#   kind <TAB> key <TAB> window <TAB> pane <TAB> parent-slug <TAB> min-age-s <TAB> detail
# An empty field is written `-`: a tab is whitespace to `read`, so two tabs
# in a row are ONE separator, and every field after an empty one would move.
# It reads only what is published, so --health asks it the same questions a
# pass does and gets the same answers.
declare -A RP_STATE=() RP_SID=() RP_OPT=() RP_NAME=() RP_TAGS=() RP_IDLE=() RP_PIDPANE=()
declare -A RP_TPAR=() RP_TPANE=() RP_TWID=()
REPORT_ROWS=""
report_load() {
  local sid name pane st act idle opt pid tags slug par wid tpane _r
  RP_STATE=(); RP_SID=(); RP_OPT=(); RP_NAME=(); RP_TAGS=(); RP_IDLE=(); RP_PIDPANE=()
  RP_TPAR=(); RP_TPANE=(); RP_TWID=()
  # Empty fields filled with `-` on the way in, for the reason above.
  if [ -f "$STATUS" ]; then
    while IFS=$'\t' read -r sid name pane _r _r st _r _r _r _r _r opt _r idle _r _r _r _r pid _r tags; do
      [ -n "$pane" ] && [ "$pane" != - ] || continue
      RP_STATE[$pane]="$st"; RP_SID[$pane]="$sid"; RP_OPT[$pane]="$opt"; RP_NAME[$pane]="$name"
      RP_TAGS[$pane]="$tags"; RP_IDLE[$pane]="$idle"
      [ -n "$pid" ] && RP_PIDPANE[$pid]="$pane"
    done < <(awk -F'\t' -v OFS='\t' '{for (i = 1; i <= 21; i++) if ($i == "") $i = "-"; print}' "$STATUS")
  fi
  # THE OTHER HOSTS' LANES, their panes written <host>:%N. A far status that
  # is older than three of ITS passes is a host asleep or unreachable: its
  # rows are not judged at all -- "stalled" read off a frozen file would be
  # a report about nothing.
  local hf hst
  for hf in "$HOSTS_DIR"/*/status.tsv; do
    [ -f "$hf" ] || continue
    hst="$(basename "$(dirname "$hf")")"
    [ -n "$(find "$hf" -mmin -$(( (INTERVAL * 3 + 59) / 60 + 1 )) 2>/dev/null)" ] || continue
    while IFS=$'\t' read -r sid name pane _r _r st _r _r _r _r _r opt _r idle _r _r _r _r pid _r tags; do
      [ -n "$pane" ] && [ "$pane" != - ] || continue
      pane="$hst:$pane"
      RP_STATE[$pane]="$st"; RP_SID[$pane]="$sid"; RP_OPT[$pane]="$opt"; RP_NAME[$pane]="$name"
      RP_TAGS[$pane]="$tags"; RP_IDLE[$pane]="$idle"
    done < <(awk -F'\t' -v OFS='\t' '{for (i = 1; i <= 21; i++) if ($i == "") $i = "-"; print}' "$hf")
  done
  if [ -f "$TREE" ]; then
    while IFS=$'\t' read -r slug par wid tpane _r; do
      [ -n "$slug" ] || continue
      [ "$par" = - ] && par=""
      RP_TPAR[$slug]="$par"; RP_TWID[$slug]="$wid"; RP_TPANE[$slug]="$tpane"
    done < <(awk -F'\t' -v OFS='\t' '{for (i = 1; i <= 6; i++) if ($i == "") $i = "-"; print}' "$TREE")
  fi
}

# One problem. Tabs and newlines folded out: the detail ends up in one typed line.
report_add() {
  local d="${7//$'\t'/ }"; d="${d//$'\n'/ }"
  REPORT_ROWS+="$1"$'\t'"$2"$'\t'"${3:--}"$'\t'"${4:--}"$'\t'"${5:--}"$'\t'"$6"$'\t'"$d"$'\n'
}

# THE e2e-slot RUNS HOLDING A SLOT, and since when. A holder is an e2e-slot
# whose child is the command it runs; a waiter's only child is `sleep 5` (or a
# `flock` an --exclusive run is blocked in). The hold began when that child
# started, NOT when e2e-slot did: a run can queue for hours first. Not the
# lock files: the pid in /proc/locks is the `flock` process that took the
# lock and exited, so it names nobody (checked on this box, 2026-10-22).
# Prints: pid <TAB> held-seconds <TAB> owning-pane-or-empty <TAB> command
report_e2e_holders() {
  local d pid kid kc age best up hops owner c
  local -a a k
  for d in "$PROC"/[0-9]*; do
    pid="${d#"$PROC"/}"
    mapfile -d '' -t a 2>/dev/null < "$d/cmdline" || continue
    [ ${#a[@]} -gt 0 ] || continue          # a kernel thread has no argv
    # `e2e-slot ...` or `bash /path/e2e-slot ...` (its shebang runs it so).
    case "${a[0]##*/}/${a[1]:-}" in e2e-slot/*|*/e2e-slot) ;; *) continue ;; esac
    # A subshell e2e-slot forks (lane_dev) carries the same argv; it is not
    # a second run. By the parent's own argv, never a substring of it: the
    # tool shell that started the real one has "e2e-slot" in its -c text.
    read -r -a k <<<"$(proc_cmd "${PROC_PPID[$pid]:-0}")"
    case "${k[0]##*/}/${k[1]:-}" in e2e-slot/*|*/e2e-slot) continue ;; esac
    best=-1
    for kid in ${PROC_KIDS[$pid]-}; do
      mapfile -d '' -t k 2>/dev/null < "$PROC/$kid/cmdline" || continue
      kc="${k[*]}"
      [ "$kc" = "sleep 5" ] && continue
      [ "${k[0]##*/}" = flock ] && continue
      age="$(proc_age "$kid")"
      [ "$age" -gt "$best" ] && best="$age"
    done
    [ "$best" -ge 0 ] || continue
    owner=""; up="$pid"; hops=0
    while [ -n "$up" ] && [ "$up" != 0 ] && [ "$hops" -lt 40 ]; do
      [ -n "${RP_PIDPANE[$up]-}" ] && { owner="${RP_PIDPANE[$up]}"; break; }
      up="${PROC_PPID[$up]-}"; hops=$(( hops + 1 ))
    done
    # ONE ROW PER HOLDER. An argv can carry newlines -- `e2e-slot -- bash -c
    # '<a multi-line script>'`, MEASURED 2026-10-23 on a 50-int run -- and each
    # would have started a row of its own with no held time ("integer
    # expected" from --health). An empty owner is written `-`: tab is IFS
    # whitespace, so an empty field between two tabs would vanish on the read
    # and shift the command into the owner's place.
    c="${a[*]:0:12}"; c="${c//[$'\n\t\r']/ }"
    printf '%s\t%s\t%s\t%s\n' "$pid" "$best" "${owner:--}" "$c"
  done
}

# The parent slug of a window, from the tree. Empty for a root.
report_parent_of() {
  local slug; slug="$(lane_slug_of "$1")"
  [ -n "$slug" ] && [ "$slug" != - ] || return 0
  printf '%s' "${RP_TPAR[$slug]-}"
}

report_collect() {
  local now="$1" pane name st idle tags slug lane d grace pid held owner cmd f v why p tg
  REPORT_ROWS=""
  [ "$REPORT" = off ] && return 0
  report_load
  grace=$(( ${STALL_MIN:-15} * 60 )); [ "$grace" -gt 0 ] || grace=900
  for pane in "${!RP_STATE[@]}"; do
    name="${RP_NAME[$pane]}"; st="${RP_STATE[$pane]}"; idle="${RP_IDLE[$pane]}"; tags="${RP_TAGS[$pane]}"
    case "$idle" in ''|*[!0-9]*) idle=0 ;; esac
    lane="$(lane_slug_of "$name")"
    case "$st" in
      # Stranded is a stall two hours on, and its own kind -- a new key, so
      # the parent hears the change once more -- but not the phone's: the
      # phone has its own stranded alert (MUXTOPUS_NOTIFY_STRANDED).
      stalled|stranded)
        d="idle $(dur_hm "$idle") at its prompt, handover open, nothing running"
        [ "$st" = stranded ] && d+=", and nothing pending will touch it"
        [[ ",$tags," == *",asking,"* ]] && d+="; its QUESTIONS file is unanswered"
        report_add "$st" "$st:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" 0 "$d" ;;
      waiting)
        # A question menu has its own clock and its own message (ask_pass).
        [ -n "${MENU_PANE[$pane]-}" ] && continue
        report_add prompt "prompt:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" 0 \
          "waits at a permission or question prompt nobody has answered" ;;
      due|queued|resume-due)
        report_add limit "limit:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" "$grace" \
          "its usage limit has reset and it has not resumed ($st)" ;;
      limited)
        # Prompted already and still sitting at the banner: the continue
        # message did not take. Read from the ACTION column, field 8.
        if awk -F'\t' -v p="$pane" '$3 == p && $8 == "already-prompted" {f=1} END{exit !f}' "$STATUS" 2>/dev/null; then
          report_add limit "limit:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" "$grace" \
            "was sent the continue message after its limit reset and is still at the limit banner"
        fi ;;
      background)
        # Not a stall (something runs), but not unlimited either: an hour at
        # the prompt behind a shell is a shell that is probably not ending.
        if [ "${REPORT_BG_MIN:-0}" -gt 0 ] 2>/dev/null && [ "$idle" -ge $(( REPORT_BG_MIN * 60 )) ]; then
          d="idle $(dur_hm "$idle") at its prompt with a background shell still running"
          [[ ",$tags," == *",e2e-wait,"* ]] && d+=" (it is an e2e-slot wait)"
          [[ ",$tags," == *",e2e,"* ]] && d+=" (an e2e run)"
          tg="${tags//,/ }"; [ "$tags" != - ] && [ -n "$tags" ] && d+="; tags: $tg"
          report_add bgidle "bgidle:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" 0 "$d"
        fi ;;
      done)
        d="finished (its handover is in done/), window still open"
        case "$CLOSE_FINISHED" in
          ''|*[!0-9]*) ;;
          *) d+="; closing it once idle ${CLOSE_FINISHED}m (WATCHDOG_CLOSE_FINISHED)" ;;
        esac
        report_add finished "finished:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" 0 "$d" ;;
    esac
    # AN e2e-slot WAIT (the lane's own, whatever its state): from the process
    # walk this pass (TAG_WAIT, seconds), so only this host's lanes.
    if [ "${REPORT_E2EWAIT_MIN:-0}" -gt 0 ] 2>/dev/null && [[ ",$tags," == *",e2e-wait,"* ]]; then
      held="${TAG_WAIT[${RP_SID[$pane]-}]-0}"
      case "$held" in ''|*[!0-9]*) held=0 ;; esac
      if [ "$held" -ge $(( REPORT_E2EWAIT_MIN * 60 )) ]; then
        report_add e2ewait "e2ewait:$name:$pane" "$name" "$pane" "$(report_parent_of "$name")" 0 \
          "waiting $(dur_hm "$held") for an e2e slot; whatever holds them is not finishing"
      fi
    fi
  done
  # The slots. PROC_* is this pass's process walk (proc_scan).
  if [ "${REPORT_E2E_MIN:-0}" -gt 0 ] 2>/dev/null; then
    while IFS=$'\t' read -r pid held owner cmd; do
      case "$held" in ''|*[!0-9]*) continue ;; esac
      [ "$owner" = - ] && owner=""
      [ -n "$pid" ] && [ "$held" -ge $(( REPORT_E2E_MIN * 60 )) ] || continue
      name="-"; p=""
      if [ -n "$owner" ]; then name="${RP_NAME[$owner]:--}"; p="$(report_parent_of "$name")"; fi
      report_add e2e "e2e:$pid" "$name" "$owner" "$p" 0 \
        "an e2e slot held $(dur_hm "$held") by pid $pid: ${cmd:0:100}"
    done < <(report_e2e_holders)
  fi
  # The lost runs. The lane is told first (lost_pass); its parent only when
  # the same label was lost twice, or the second line to the lane has had
  # LOST_RENUDGE_MIN without a requeue -- `lost` is --health's alone.
  local lslug llabel lcnt lwhen lnud llast lcause lcmd lcwd lkind
  while IFS=$'\t' read -r lslug llabel lcnt lwhen lnud llast lcause lcmd lcwd; do
    [ -n "$llabel" ] || continue
    d="$(lost_what "$lcmd") lost: $lslug $llabel"
    [ "$lcause" != - ] && d+=" ($lcause)"
    d+=", lost $(( lcnt + 1 )) time(s), the lane told ${lnud}x"
    [ "$lnud" -gt 0 ] 2>/dev/null && d+=" (last $(date -d "@$llast" '+%H:%M' 2>/dev/null))"
    lkind=lost
    if [ "$lcnt" -ge 1 ] 2>/dev/null; then lkind=lost-again
    elif [ "$LOST_RETRIES" = 0 ] && [ "$LOST_NUDGE" = on ]; then
      lkind=lost-again; d+=" (WATCHDOG_LOST_RUN_RETRIES=0: it is not asked to requeue; mux-done retry $llabel does it by hand)"
    elif [ "$lnud" -ge "$LOST_RETRIES" ] 2>/dev/null && [ "$lnud" -gt 0 ] && [ $(( now - llast )) -ge $(( LOST_RENUDGE_MIN * 60 )) ]; then
      lkind=lost-again; d+=" and it has not requeued it"
    fi
    pane="$(lane_pane_of "$lslug")"; name="$lslug"
    [ -n "$pane" ] && name="${RP_NAME[$pane]:-$lslug}"
    report_add "$lkind" "lost:$lslug:$llabel:$(( lcnt + 1 ))" "$name" "$pane" "${RP_TPAR[$lslug]-}" 0 "$d: ${lcmd:0:120}"
  done < <([ -d "$DONE_DIR" ] && lost_runs)
  # Memory: the guard's own verdict, and the entries it is holding.
  if [ "${REPORT_MEM_MIN:-0}" -gt 0 ] 2>/dev/null && [ -f "$MEMORY" ] && [ -f "$SCHED_WHY" ]; then
    local mst msince mreason
    IFS=$'\t' read -r _ _ _ mst msince mreason < "$MEMORY"
    if [ "$mst" = low ] && [ -n "$msince" ] && [ $(( now - msince )) -ge $(( REPORT_MEM_MIN * 60 )) ]; then
      local -A held_under=()
      while IFS=$'\t' read -r f v why _; do
        [ "$v" = held ] && [[ "$why" == "held: memory"* ]] || continue
        p="$(sched_field "$SCHEDULES/$f" parent)"
        [ -n "$p" ] || p="$(lane_slug_of "$(sched_field "$SCHEDULES/$f" window)")"
        held_under[${p:--}]+="${held_under[${p:--}]:+, }$(sched_slug "$SCHEDULES/$f")"
      done < "$SCHED_WHY"
      for p in "${!held_under[@]}"; do
        report_add memory "memory:$p" "-" "" "${p#-}" 0 \
          "memory has been low for $(dur_hm $(( now - msince ))) ($mreason), holding ${held_under[$p]}"
      done
    fi
  fi
  # The watched units (units_pass). A file older than UNITS_STALE_MIN is a
  # host that has not answered since: what it said then is not judged now.
  if [ "${REPORT_UNIT_FAILS:-0}" -gt 0 ] 2>/dev/null; then
    local uh uf un ufails ufirst uok uerr urun
    for uh in local $(lane_hosts); do
      uf="$(units_file "$uh")"
      [ -f "$uf" ] && [ -n "$(find "$uf" -mmin -"$UNITS_STALE_MIN" 2>/dev/null)" ] || continue
      while IFS=$'\t' read -r un ufails ufirst uok uerr urun; do
        case "$ufails" in ''|*[!0-9]*) continue ;; esac
        [ "$ufails" -ge "$REPORT_UNIT_FAILS" ] || continue
        d="failed $ufails runs in a row on $uh"
        [ "$ufirst" != - ] && d+=" since $(date -d "@$ufirst" '+%m-%d %H:%M' 2>/dev/null)"
        if [ "$uok" != - ]; then d+=" (last success $(date -d "@$uok" '+%m-%d %H:%M' 2>/dev/null))"
        else d+=" (no success in the journal's last $UNITS_DAYS days)"; fi
        [ -n "$uerr" ] && [ "$uerr" != - ] && d+=": ${uerr:0:160}"
        case "$urun" in ''|-|*[!0-9]*) ;; *) d+="; a run is under way since $(date -d "@$urun" '+%m-%d %H:%M' 2>/dev/null)" ;; esac
        # The key carries the first failure, so a unit that recovers and
        # fails again later is a new problem, said at once.
        report_add unit "unit:$uh:$un:$ufirst" "$un" "" "$REPORT_UNIT_PARENT" 0 "$d"
      done < "$uf"
    done
  fi
  return 0
}

# WHERE A REPORT CAN BE TYPED. 0 and REPORT_TO=<pane> when the parent is a
# live claude session that may be typed into now; 1 otherwise, with
# REPORT_WHY saying why not. The rules are the resume path's: never into a
# window that is asking a question (an Enter would answer it), never into one
# stopped at a limit or paused by a wind-down (it would start a turn the
# budget is being saved from), never into an opted-out session, and never
# while disarmed or in a dry run. A WORKING parent is fine: Claude Code queues
# a line typed during a turn and reads it when the turn reaches it.
report_target() {
  local parent="$1" enabled="$2" pane st text
  REPORT_TO=""; REPORT_WHY=""
  if [ -z "$parent" ]; then REPORT_WHY="no parent"; return 1; fi
  if [ "$REPORT" = notify-only ]; then REPORT_WHY="WATCHDOG_REPORT=notify-only"; return 1; fi
  pane="${RP_TPANE[$parent]-}"
  if [ -z "$pane" ] || [ -z "${RP_STATE[$pane]-}" ]; then REPORT_WHY="parent $parent has no live session"; return 1; fi
  # The tree's pane id outlives the tmux server that issued it: after a
  # restart the parent's old %N can belong to some other lane's window, and a
  # report typed there is read by the wrong session as its own instruction.
  # So the pane must still be the parent's window, by name.
  if [ "$(lane_slug_of "${RP_NAME[$pane]-}")" != "$parent" ]; then
    REPORT_WHY="parent $parent has no live session (its pane $pane is now ${RP_NAME[$pane]-another window})"; return 1
  fi
  st="${RP_STATE[$pane]}"
  case "$st" in
    waiting|asking|limited|due|queued|resume-due|paused)
      REPORT_WHY="parent $parent is $st"; return 1 ;;
  esac
  if [ "${RP_OPT[$pane]-0}" = 1 ]; then REPORT_WHY="parent $parent is opted out"; return 1; fi
  if [ "$enabled" != 1 ]; then REPORT_WHY="the watchdog is disarmed"; return 1; fi
  # One capture, at the moment of typing: the state is up to a pass old.
  text="$(pane_tmux "$pane" capture-pane -p 2>/dev/null)" || { REPORT_WHY="parent pane $pane is gone"; return 1; }
  if prompt_scan "$text" || menu_scan "$text"; then REPORT_WHY="parent $parent is at a prompt"; return 1; fi
  REPORT_TO="$pane"
  return 0
}

# A line, typed: the text LITERALLY (-l, so nothing in it is read as a key
# name), then Enter as a call of its own. MEASURED 2026-10-11: text and Enter
# in ONE send-keys left the text sitting unsent in the prompt -- the Enter is
# swallowed by the paste detection.
report_type() {
  pane_tmux "$1" send-keys -l "$2" 2>/dev/null || return 1
  sleep 1
  pane_tmux "$1" send-keys Enter 2>/dev/null
}

# Where a window is, as a person types it: claude:21.
report_where() {
  [ -n "$1" ] || return 0
  # A pane on another host is said with the host first, "pc claude:4": the
  # parent reaching it types `ssh <host> tmux ...`, not into its own server.
  case "$1" in
    *:%*) local w; w="$(pane_tmux "$1" display-message -p '#{session_name}:#{window_index}' 2>/dev/null)"             && printf '%s %s' "${1%%:*}" "$w" ;;
    *) mux_tmux display-message -p -t "$1" '#{session_name}:#{window_index}' 2>/dev/null ;;
  esac
}

# A lane at its context cap writes a CHECKPOINT line into its handover and
# stops, on purpose: a fresh window is relaunched from that handover. ANY
# text typed into it starts a turn in the oversized context it stopped to
# leave -- "continue" pushed it past the cap, and so did the "checkpoint and
# stop" this used to type instead (the lane resumed, re-read its whole
# context to obey, and went on). So it is never typed into: the stall
# becomes one `checkpoint <slug>` line to its parent (report_pass), and the
# lost-notification nudge passes it by (done_pass). The test: is the exact
# marker phrase "CHECKPOINT for relaunch"
# (case-sensitive, as lanes write it) in the last ~8 lines (a trailing "msq:"
# or similar line may follow it) or in the first ~5 (a lane that wrote it as
# the title or a bare top line)? Deeper in the file the word is log prose
# about a past event and does not count. 0 when it is.
at_cap_checkpoint() {
  local f="$HANDOVERS/STATUS-$1.md"
  [ -n "$1" ] && [ -f "$f" ] || return 1
  tail -n 8 "$f" 2>/dev/null | grep -q 'CHECKPOINT for relaunch' && return 0
  head -n 5 "$f" 2>/dev/null | grep -q 'CHECKPOINT for relaunch'
}

# THE OPT-IN NUDGE (WATCHDOG_NUDGE_STALLED). Once per stall episode: the
# ledger key lives exactly as long as the stall does. 0 when it typed.
report_nudge() {
  local pane="$1" name="$2" enabled="$3" lane text prio msg
  NUDGE_WHY=""
  lane="$(lane_slug_of "$name")"
  [ "$enabled" = 1 ] || { NUDGE_WHY="disarmed"; return 1; }
  [ "${RP_OPT[$pane]-0}" = 1 ] && { NUDGE_WHY="opted out"; return 1; }
  # A lane that ended its turn on an unanswered question is waiting for an
  # ANSWER; "your job has ended" would be the wrong thing to tell it.
  [[ ",${RP_TAGS[$pane]-}," == *",asking,"* ]] && { NUDGE_WHY="its QUESTIONS file is unanswered"; return 1; }
  # A nudge starts a turn, so it is one more working window: the cap and the
  # session line hold it the way they hold a launch.
  if [ "$BUDGET" = on ]; then
    prio="${TAG_PRIO[$lane]-p1}"
    budget_gate "$prio" 0 || { NUDGE_WHY="${BG_HOLD_WHY:-held by the budget}"; return 1; }
  fi
  text="$(pane_tmux "$pane" capture-pane -p 2>/dev/null)" || { NUDGE_WHY="pane gone"; return 1; }
  if grep -q "esc to interrupt" <<<"$text" || prompt_scan "$text" || menu_scan "$text"; then
    NUDGE_WHY="no longer at its prompt"; return 1
  fi
  msg="$NUDGE_MSG"
  report_type "$pane" "$msg" || { NUDGE_WHY="send-keys failed"; return 1; }
  [ "$BUDGET" = on ] && budget_started nudge "$lane"
  log "nudged $name (pane $pane): stalled, WATCHDOG_NUDGE_STALLED=on"
  return 0
}

# THE LOST NOTIFICATION, WITH EVIDENCE (WATCHDOG_DONE_NUDGE; mux-done's header).
# The stall report above can only say "idle, nothing running"; a marker says
# WHICH run ended and how. Typed once per marker: the file is renamed .nudged
# when typed, .seen when the window had a turn after the run ended (it heard),
# and either is swept after a week. Same gates as the stall nudge: at its
# prompt, not asking, not opted out, inside the budget.
done_pass() {
  local now="$1" enabled="$2" pane name lane st idle m mt age text prio
  [ "$DONE_NUDGE" = off ] || [ "$DRY" = 1 ] || [ "$enabled" != 1 ] && return 0
  case "$DONE_NUDGE" in ''|*[!0-9]*) return 0 ;; esac
  [ -d "$DONE_DIR" ] || return 0
  find "$DONE_DIR" -type f \( -name '*.nudged' -o -name '*.seen' \) -mtime +7 -delete 2>/dev/null
  report_load
  for pane in "${!RP_STATE[@]}"; do
    case "$pane" in *:%*) continue ;; esac
    name="${RP_NAME[$pane]}"; lane="$(lane_slug_of "$name")"
    [ -n "$lane" ] && [ -d "$DONE_DIR/$lane" ] || continue
    st="${RP_STATE[$pane]}"; idle="${RP_IDLE[$pane]}"
    case "$idle" in ''|*[!0-9]*) continue ;; esac
    for m in "$DONE_DIR/$lane"/*.done; do
      [ -f "$m" ] || continue
      mt="$(stat -c %Y "$m" 2>/dev/null)" || continue
      age=$(( now - mt ))
      [ "$age" -ge $(( DONE_NUDGE * 60 )) ] || continue
      # A turn began after the run ended -- the notification, most likely: idle
      # counts from the last activity, so it is SHORTER than the marker's age.
      # A minute of slack for the turn that wrote the line and ended.
      if [ "$idle" -lt $(( age - 60 )) ]; then mv -f "$m" "$m.seen"; continue; fi
      case "$st" in idle|stalled|stranded|orchestrating) ;; *) continue ;; esac
      [ "${RP_OPT[$pane]-0}" = 1 ] && continue
      [[ ",${RP_TAGS[$pane]-}," == *",asking,"* ]] && continue
      at_cap_checkpoint "$lane" && continue
      if [ "$BUDGET" = on ]; then
        prio="${TAG_PRIO[$lane]-p1}"
        budget_gate "$prio" 0 || continue
      fi
      text="$(pane_tmux "$pane" capture-pane -p 2>/dev/null)" || continue
      if grep -q "esc to interrupt" <<<"$text" || prompt_scan "$text" || menu_scan "$text"; then continue; fi
      text="[muxtopus] A background run of yours finished $(dur_hm "$age") ago and this window has been idle since, so its notification looks lost: $(head -c 500 "$m" | tr '\n\t' '  '). Read its output, then continue from your handover's next step."
      report_type "$pane" "$text" || continue
      mv -f "$m" "$m.nudged"
      [ "$BUDGET" = on ] && budget_started nudge "$lane"
      log "done-nudged $name (pane $pane): $(basename "$m") is $(dur_hm "$age") old and the window idle $(dur_hm "$idle"), WATCHDOG_DONE_NUDGE=${DONE_NUDGE}m"
      break
    done
  done
  return 0
}

# THE LOST RUN (WATCHDOG_LOST_RUN_NUDGE; mux-done's header). MEASURED
# 2026-10-24: a lane's queued e2e rerun -- `mux-done run ... -- e2e-slot ...`
# in a background shell, still waiting for a slot, swap 13 of 15 GB -- was
# stopped by Claude Code's low-memory reaper. Its notice (read from the
# binary, 2026-10-26) says the command "was stopped because the system is
# running low on memory" and tells the agent "Do not start it again on your
# own ... start it again only when asked". The lane did exactly that, and a
# green release sat 13 h waiting for a rerun nobody had asked for. A lane
# rule to requeue at once loses to the notice in front of it; a typed line is
# the "asked".
#
# What the files say: <label>.run while mux-done runs (pid, its start time,
# start epoch, lost-before count, folder, command); <label>.done once it
# finished. A .run whose pid is gone -- or is somebody else now: the start
# time differs -- with no marker as new as the run is LOST: renamed .lost, a
# second line added (lost <TAB> when <TAB> nudges <TAB> last nudge <TAB>
# cause). Starting the label again removes the .lost and carries the count.

# The lane's live pane here, by slug. Empty when it has none on this host.
lane_pane_of() {
  local pane
  for pane in "${!RP_STATE[@]}"; do
    case "$pane" in *:%*) continue ;; esac
    [ "$(lane_slug_of "${RP_NAME[$pane]}")" = "$1" ] && { printf '%s' "$pane"; return 0; }
  done
  return 1
}

# A run finished if a marker for its label is at least as new as its start
# (an acked one is gone, but then a person or the lane read it).
run_finished() {   # run_finished DIR LABEL T0
  local m mt
  for m in "$1/$2.done" "$1/$2.done.nudged" "$1/$2.done.seen"; do
    mt="$(stat -c %Y "$m" 2>/dev/null)" || continue
    [ "$mt" -ge "$3" ] && return 0
  done
  return 1
}

# What stopped it, as far as anything here can tell: the reaper's own notice
# in the lane's transcript, timestamped after the run started -- an older one
# was about some other shell, and blaming the reaper for a reboot or a kill
# would be a guess. Only without a transcript is the screen read, where the
# notification is drawn. Else nothing is claimed.
lost_cause() {    # lost_cause SLUG T0
  local pane sid tf ts
  pane="$(lane_pane_of "$1")" || { printf 'no result, process gone'; return 0; }
  sid="${RP_SID[$pane]-}"
  if [ -n "$sid" ] && tf="$(transcript_of "$sid")"; then
    ts="$(tail -c 4000000 "$tf" 2>/dev/null | grep -F 'stopped because the system is running low on memory' | tail -1 \
          | sed -nE 's/.*"timestamp":"([^"]+)".*/\1/p')"
    if [ -n "$ts" ] && [ "$(date -d "$ts" +%s 2>/dev/null || echo 0)" -ge "${2:-0}" ]; then
      printf 'low-memory reaper'; return 0
    fi
  elif pane_tmux "$pane" capture-pane -p -S -300 2>/dev/null | grep -q 'running low on memory'; then
    printf 'low-memory reaper'; return 0
  fi
  printf 'no result, process gone'
}

# Every lost run, the ones not yet renamed included, read-only (--health uses
# it): slug, label, lost-before count, when lost, nudges, last nudge, cause,
# the command line, the folder.
lost_runs() {
  local f d label p ps t0 cnt cwd cmd k when nud last cause
  for f in "$DONE_DIR"/*/*.run "$DONE_DIR"/*/*.lost; do
    [ -f "$f" ] || continue
    d="${f%/*}"; label="${f##*/}"; label="${label%.*}"
    { IFS=$'\t' read -r p ps t0 cnt cwd cmd; IFS=$'\t' read -r k when nud last cause; } < "$f"
    case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
    if [ "${f##*.}" = run ]; then
      [ "$(pid_start_of "$p")" = "$ps" ] && continue
      run_finished "$d" "$label" "${t0:-0}" && continue
      when=""; nud=0; last=0; cause="-"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${d##*/}" "$label" "$cnt" "${when:--}" "${nud:-0}" "${last:-0}" "${cause:--}" "${cmd//$'\t'/ }" "${cwd:--}"
  done
}
pid_start_of() { local s; read -r s 2>/dev/null < "$PROC/$1/stat" || return 0; s="${s##*) }"; set -- $s; printf '%s' "${20:-}"; }

# What a lost run is called: an e2e job when it ran one.
lost_what() { case "$1" in *e2e*) printf 'e2e job' ;; *) printf 'job' ;; esac; }

lost_nth() { case "$1" in 2) printf Second ;; 3) printf Third ;; 4) printf Fourth ;; *) printf 'Notice %s, another' "$1" ;; esac; }

lost_pass() {
  local now="$1" enabled="$2" f d label p ps t0 cnt cwd cmd cause pane st text msg prio
  local slug when nud last k rest
  [ -d "$DONE_DIR" ] && [ "$DRY" != 1 ] || return 0
  [ -n "${LOST_BAD-}" ] && { log "$LOST_BAD"; LOST_BAD=""; }
  find "$DONE_DIR" -type f \( -name '*.lost' -o -name '*.tries' \) -mtime +7 -delete 2>/dev/null
  report_load
  # 1. The runs that are gone without a result become .lost.
  for f in "$DONE_DIR"/*/*.run; do
    [ -f "$f" ] || continue
    IFS=$'\t' read -r p ps t0 cnt cwd cmd < "$f" || continue
    [ "$(pid_start_of "$p")" = "$ps" ] && continue
    d="${f%/*}"; label="${f##*/}"; label="${label%.run}"; slug="${d##*/}"
    if run_finished "$d" "$label" "${t0:-0}"; then rm -f "$f"; continue; fi
    case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
    cause="$(lost_cause "$slug" "${t0:-0}")"
    { head -1 "$f"; printf 'lost\t%s\t0\t0\t%s\n' "$now" "$cause"; } > "$d/$label.lost.tmp" \
      && mv -f "$d/$label.lost.tmp" "$d/$label.lost"
    # Not a requeue that started between the read and now.
    [ "$(cut -f1 "$f" 2>/dev/null)" = "$p" ] && rm -f "$f"
    log "run lost: $slug $label ($cause) -- pid $p gone, no result; lost $(( cnt + 1 )) time(s): ${cmd:0:200}"
  done
  # 2. ONE line to the lane, and one more after LOST_RENUDGE_MIN if the label
  # was not started again. The stall nudge's gates, except that a working
  # window is fine: mux-send queues the line and the turn reads it.
  [ "$LOST_NUDGE" = on ] && [ "$enabled" = 1 ] || return 0
  for f in "$DONE_DIR"/*/*.lost; do
    [ -f "$f" ] || continue
    d="${f%/*}"; label="${f##*/}"; label="${label%.lost}"; slug="${d##*/}"
    { IFS=$'\t' read -r p ps t0 cnt cwd cmd; IFS=$'\t' read -r k when nud last cause; } < "$f"
    case "$nud" in ''|*[!0-9]*) nud=0 ;; esac
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ "$nud" -ge "$LOST_RETRIES" ] && continue
    [ "$nud" -ge 1 ] && [ $(( now - last )) -lt $(( LOST_RENUDGE_MIN * 60 )) ] && continue
    # A finished lane is not told to requeue anything.
    [ -f "$HANDOVERS/done/STATUS-$slug.md" ] && [ ! -f "$HANDOVERS/STATUS-$slug.md" ] && continue
    pane="$(lane_pane_of "$slug")" || continue
    st="${RP_STATE[$pane]}"
    case "$st" in waiting|asking|limited|due|queued|resume-due|paused) continue ;; esac
    [ "${RP_OPT[$pane]-0}" = 1 ] && continue
    [[ ",${RP_TAGS[$pane]-}," == *",asking,"* ]] && continue
    if [ "$BUDGET" = on ]; then
      prio="${TAG_PRIO[$slug]-p1}"
      budget_gate "$prio" 0 || continue
    fi
    text="$(pane_tmux "$pane" capture-pane -p 2>/dev/null)" || continue
    prompt_scan "$text" && continue
    menu_scan "$text" && continue
    case "$cause" in
      low-memory*) rest="(low-memory reaper)" ;;
      *) rest="(its process is gone and it wrote no result: the low-memory reaper, a reboot or a kill)" ;;
    esac
    msg="[muxtopus] $([ "$nud" -ge 1 ] && printf '%s notice: ' "$(lost_nth $(( nud + 1 )))")Your run $label was stopped before it finished $rest. Requeue the same command now (lane rule); say so in STATUS. This is the ask to start it again that Claude Code's notice waits for. It was, in ${cwd:-its folder}: mux-done run $label -- ${cmd:0:300} (in the background, as before). If you stopped it on purpose: mux-done ack $label."
    if "$WD_SRC/mux-send" "$pane" "$msg" >/dev/null 2>&1; then :
    else log "lost-nudge $slug $label: mux-send could not confirm the line left the box (pane $pane)"; fi
    { head -1 "$f"; printf 'lost\t%s\t%s\t%s\t%s\n' "$when" $(( nud + 1 )) "$now" "$cause"; } > "$f.tmp" && mv -f "$f.tmp" "$f"
    # The attempt, where `mux-done list` and a person can read it: when, who
    # asked, which ask of how many, and which loss of this label it was for.
    printf '%s\twatchdog\task %s of %s\tloss %s\n' "$now" $(( nud + 1 )) "$LOST_RETRIES" $(( cnt + 1 )) >> "$d/$label.tries"
    [ "$BUDGET" = on ] && budget_started nudge "$slug"
    log "lost-nudged ${RP_NAME[$pane]} (pane $pane): $label lost $(( cnt + 1 )) time(s), nudge $(( nud + 1 )) of $LOST_RETRIES, next not before ${LOST_RENUDGE_MIN}m, WATCHDOG_LOST_RUN_NUDGE=on"
  done
  return 0
}

# WATCHDOG_CLOSE_FINISHED: the sweep's closure rule (docs/orchestration.md),
# applied by the daemon. 0 when it closed the window.
report_close() {
  local pane="$1" name="$2" enabled="$3" lane wid s live
  lane="$(lane_slug_of "$name")"
  [ "$enabled" = 1 ] && [ "$DRY" != 1 ] || return 1
  [ "${RP_OPT[$pane]-0}" = 1 ] && return 1
  [ "${RP_STATE[$pane]-}" = done ] || return 1
  # Its handover is in done/ and not open again: re-read, it may have been
  # reopened since the status row was written.
  [ -f "$HANDOVERS/done/STATUS-$lane.md" ] && [ ! -f "$HANDOVERS/STATUS-$lane.md" ] || return 1
  # Nothing pending names it, or will open under it -- otherwise a late lane
  # would launch under a window that no longer exists and be drawn as a root.
  sched_names_slug "$lane" && return 1
  sched_under_slug "$lane" && return 1
  # No open window of its own children: closing a parent strands its lanes'
  # reports with nobody to hear them.
  live=",$(tree_live_windows | paste -sd, -),"
  for s in "${!RP_TPAR[@]}"; do
    [ "${RP_TPAR[$s]}" = "$lane" ] || continue
    [[ "$live" == *",${RP_TWID[$s]-x},"* ]] && return 1
    # A child on another host is open while that host still lists its pane.
    case "${RP_TWID[$s]-}" in *:*) [ -n "${RP_STATE[${RP_TPANE[$s]-x}]-}" ] && return 1 ;; esac
  done
  wid="$(pane_tmux "$pane" display-message -p '#{window_id}' 2>/dev/null)" || return 1
  [ -n "$wid" ] || return 1
  case "$pane" in
    *:%*) host_sh "${pane%%:*}" "mux_tmux kill-window -t $wid" >/dev/null 2>&1 || return 1 ;;
    *) mux_tmux kill-window -t "$wid" 2>/dev/null || return 1 ;;
  esac
  log "closed finished window $name ($wid, pane $pane): handover in done/, idle $(dur_hm "${RP_IDLE[$pane]:-0}"), WATCHDOG_CLOSE_FINISHED=$CLOSE_FINISHED -- claude --resume ${RP_SID[$pane]} reopens it"
  return 0
}

# Which kinds go to the phone when no parent can hear them. `finished`,
# `prompt` and `stranded` do not: the phone was told those already
# (MUXTOPUS_NOTIFY_DONE, _WAITING, _STRANDED), and a second message for the
# same news is noise -- on this box, four lanes stranded for weeks would have
# been one message an hour, forever.
report_phone_kind() { case "$1" in stalled|limit|e2e|e2ewait|bgidle|memory|lost-again|unit|checkpoint) return 0 ;; esac; return 1; }

# Once a pass, after the states and the schedules are judged.
report_pass() {
  local now="$1" enabled="$2" kind key name pane parent minage detail first last
  local due item where dest line n nudged
  local -A first_of=() last_of=() keep=() lines=() count=() dests=()
  [ "$REPORT" = off ] && { [ "$DRY" = 1 ] || rm -f "$REPORTS"; return 0; }
  report_collect "$now"
  if [ -f "$REPORTS" ]; then
    while IFS=$'\t' read -r key first last; do
      [ -n "$key" ] && { first_of[$key]="$first"; last_of[$key]="$last"; }
    done < "$REPORTS"
  fi
  while IFS=$'\t' read -r kind key name pane parent minage detail; do
    [ -n "$kind" ] || continue
    [ "$pane" = - ] && pane=""; [ "$parent" = - ] && parent=""
    first="${first_of[$key]:-$now}"; last="${last_of[$key]-}"
    keep[$key]="$first"$'\t'"$last"
    [ $(( now - first )) -ge "$minage" ] || continue
    # A run lost once is the lane's to requeue: lost_pass has told it.
    [ "$kind" = lost ] && continue
    due=""; nudged=""
    # A LANE AT ITS CONTEXT CAP (at_cap_checkpoint) is idle because it
    # stopped for a fresh relaunch, not because it lost its way: it is not
    # nudged, whatever WATCHDOG_NUDGE_STALLED says, and its parent -- the one
    # that relaunches it -- hears `checkpoint <slug>` once, never repeated.
    if { [ "$kind" = stalled ] || [ "$kind" = stranded ]; } && [ "$name" != - ] \
       && at_cap_checkpoint "$(lane_slug_of "$name")"; then
      [ -n "$last" ] && continue
      name="$(lane_slug_of "$name")"; kind=checkpoint
      # It stopped at its cap and was told to commit first; what it left
      # uncommitted is committed now, once, so the relaunch starts from git.
      [ -n "$pane" ] && wip_commit_logged "$name" "${SNAP_CWD[$pane]-}" "at its context cap"
      detail="stopped at its context cap (its handover says CHECKPOINT for relaunch); not nudged -- relaunch it fresh from its handover"
    fi
    # THE NUDGE, before the report, so the report can say it happened.
    if { [ "$kind" = stalled ] || [ "$kind" = stranded ]; } && [ "$NUDGE_STALLED" = on ] && [ "$DRY" != 1 ] && [ -n "$pane" ]; then
      if [ -z "${first_of[nudge:$key]+x}" ]; then
        if report_nudge "$pane" "$name" "$enabled"; then
          nudged=1; keep[nudge:$key]="$now"$'\t'"$now"
          detail+=" -- nudged it to continue (WATCHDOG_NUDGE_STALLED)"
        else
          detail+=" -- not nudged: $NUDGE_WHY"
        fi
      else
        keep[nudge:$key]="${first_of[nudge:$key]}"$'\t'"${last_of[nudge:$key]}"
      fi
    fi
    if [ -z "$last" ] || [ -n "$nudged" ]; then
      due=new
    elif [ "$kind" != finished ] && [ "${REPORT_REPEAT_MIN:-0}" -gt 0 ] 2>/dev/null \
         && [ $(( now - last )) -ge $(( REPORT_REPEAT_MIN * 60 )) ]; then
      due=still
    fi
    # Closing is its own clock (the window's idle time), whether or not the
    # finished line is due this pass.
    if [ "$kind" = finished ] && [ -n "$pane" ]; then
      case "$CLOSE_FINISHED" in
        ''|*[!0-9]*) ;;
        *) if [ "${RP_IDLE[$pane]:-0}" -ge $(( CLOSE_FINISHED * 60 )) ] 2>/dev/null \
              && report_close "$pane" "$name" "$enabled"; then
             detail="finished (its handover is in done/); closed its window (WATCHDOG_CLOSE_FINISHED)"
             unset 'keep[$key]'
             [ -n "$last" ] && continue
             due=new
           fi ;;
      esac
    fi
    [ -n "$due" ] || continue
    where=""; [ -n "$pane" ] && [ "$name" != - ] && where="$(report_where "$pane")"
    if [ "$name" = - ]; then item="$kind: $detail"
    else item="$kind ${name}${where:+ ($where)}: $detail"; fi
    [ "$due" = still ] && item+=" (still, since $(date -d "@$first" '+%H:%M' 2>/dev/null))"
    if report_target "$parent" "$enabled"; then
      dest="$REPORT_TO"
    elif report_phone_kind "$kind"; then
      dest=phone
    else
      log "report: $item -- not sent ($REPORT_WHY; the phone already hears of this)"
      [ "$DRY" = 1 ] || keep[$key]="$first"$'\t'"$now"
      continue
    fi
    lines[$dest]+="${lines[$dest]:+; }$item"
    count[$dest]=$(( ${count[$dest]:-0} + 1 ))
    dests[$dest]="${dests[$dest]:-$parent}"
    [ "$dest" = phone ] && [ -n "$REPORT_WHY" ] && dests[$dest]="$REPORT_WHY"
    [ "$DRY" = 1 ] || keep[$key]="$first"$'\t'"$now"
  done <<<"$REPORT_ROWS"

  for dest in "${!lines[@]}"; do
    n="${count[$dest]}"
    if [ "$dest" = phone ]; then
      line="${lines[$dest]}"
      if [ "$DRY" = 1 ]; then echo "WOULD-REPORT to the phone: $line"; continue; fi
      if [ "$NOTIFY_READY" = 1 ]; then
        notify_send "" "" "$n lane problem(s)" "$line"$'\n\n'"claude-watchdog.sh --health lists them."
        log "report to the phone (${dests[$dest]}): $line"
      else
        log "report: nowhere to send it (${dests[$dest]}, and no phone is configured): $line"
      fi
      continue
    fi
    line="MUXTOPUS watchdog ($(date +%H:%M)), a machine report for ${dests[$dest]}, not the owner: $n problem(s) with your lanes -- ${lines[$dest]}. Act on it (nudge, answer, close or re-plan); claude-watchdog.sh --health lists them."
    [ ${#line} -gt 1500 ] && line="${line:0:1496} ..."
    if [ "$DRY" = 1 ]; then echo "WOULD-REPORT to $dest: $line"; continue; fi
    if report_type "$dest" "$line"; then
      log "report to ${dests[$dest]} (pane $dest): ${lines[$dest]}"
    else
      log "report to ${dests[$dest]} (pane $dest) FAILED to type: ${lines[$dest]}"
    fi
  done

  [ "$DRY" = 1 ] && return 0
  # A PROBLEM THIS PASS DID NOT SEE IS NOT FORGOTTEN AT ONCE. The ledger used
  # to be exactly this pass's rows, so one pass that missed a row -- an e2e
  # holder the process walk did not catch, a status file between writes --
  # dropped its key, and the next pass that saw it again called it NEW and
  # sent it. MEASURED 2026-10-23: one 50-int slot held for five hours was
  # reported to its parent at 14:16, 14:26, 14:36, 14:47, 14:49 and 14:52
  # with WATCHDOG_REPORT_REPEAT_MIN=60. So a reported key stays for one
  # repeat interval after it was last sent (60 minutes when repeats are off):
  # the dedupe holds per key, and a problem that really ended and comes back
  # later than that is new again. Nudge keys keep their own rule -- one
  # nudge per stall episode -- and are not held.
  local hold=$(( ${REPORT_REPEAT_MIN:-0} * 60 ))
  [ "$hold" -gt 0 ] 2>/dev/null || hold=3600
  for key in "${!last_of[@]}"; do
    [ -n "${keep[$key]+x}" ] && continue
    case "$key" in nudge:*) continue ;; esac
    last="${last_of[$key]}"
    case "$last" in ''|*[!0-9]*) continue ;; esac
    [ $(( now - last )) -lt "$hold" ] && keep[$key]="${first_of[$key]}"$'\t'"$last"
  done
  : > "$REPORTS.tmp"
  for key in "${!keep[@]}"; do printf '%s\t%s\n' "$key" "${keep[$key]}" >> "$REPORTS.tmp"; done
  mv "$REPORTS.tmp" "$REPORTS"
  return 0
}

# ------------------------------------------------- questions nobody answers
# asking.tsv: pane, sid, sha, first seen, told at, phoned at, window, the
# question's first line. A row lives exactly as long as the menu does, so one
# question is told once and the next one is new.
ASKING="$STATE_DIR/asking.tsv"
declare -A MENU_PANE=()
ASK_ROWS=""
ask_since() {
  awk -F'\t' -v p="$1" -v s="$2" '$1==p && $3==s {print $4; exit}' "$ASKING" 2>/dev/null
}

# Tell whoever orchestrates the lane in pane $1: this machine's configured
# orchestrator window (mux-send), else the lane's parent window. 0 and
# TOLD_WHO on success.
ask_tell() {
  local name="$1" msg="$2" enabled="$3" parent
  TOLD_WHO=""
  [ "$enabled" = 1 ] && [ "$REPORT" = on ] || return 1
  if "$WD_SRC/mux-send" orchestrator "$msg" >/dev/null 2>&1; then TOLD_WHO="the orchestrator window"; return 0; fi
  parent="$(report_parent_of "$name")"
  report_target "$parent" "$enabled" && report_type "$REPORT_TO" "$msg" || return 1
  TOLD_WHO="its parent $parent"
  return 0
}

ask_pass() {
  local now="$1" enabled="$2" pane sid sha since name q old told phoned age lane where msg tmp
  [ "$DRY" != 1 ] || return 0
  [ -n "$ASK_ROWS" ] || { rm -f "$ASKING"; return 0; }
  report_load
  tmp="$ASKING.tmp"; : > "$tmp"
  while IFS=$'\t' read -r pane sid sha since name q; do
    [ -n "$pane" ] || continue
    old="$(awk -F'\t' -v p="$pane" -v s="$sha" '$1==p && $3==s {print $5 "\t" $6; exit}' "$ASKING" 2>/dev/null)"
    told="${old%%$'\t'*}"; phoned="${old#*$'\t'}"
    [ -n "$told" ] || told=-
    [ -n "$phoned" ] || phoned=-
    age=$(( now - since ))
    lane="$(lane_slug_of "$name")"; [ -n "$lane" ] && [ "$lane" != - ] || lane="$name"
    if [ "$told" = - ] && [ "$ASK_MIN" -gt 0 ] && [ "$age" -ge $(( ASK_MIN * 60 )) ]; then
      where="$(report_where "$pane")"
      msg="[muxtopus] watchdog, a machine report: lane $lane${where:+ ($where)} has sat $(dur_hm "$age") at a question nobody has answered: \"${q:0:200}\". Answer it in that window, or tell the owner."
      if ask_tell "$name" "$msg" "$enabled"; then
        told="$now"
        log "asking: told $TOLD_WHO that $lane has waited $(dur_hm "$age"): ${q:0:200}"
      fi
    fi
    if [ "$phoned" = - ] && [ "$ASK_PHONE_MIN" -gt 0 ] && [ "$age" -ge $(( ASK_PHONE_MIN * 60 )) ] \
       && [ "$NOTIFY_READY" = 1 ]; then
      notify_send "" "" "still asking: $lane" "unanswered for $(dur_hm "$age"): ${q:0:200}"
      phoned="$now"
      log "asking: told the phone that $lane has waited $(dur_hm "$age")"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pane" "$sid" "$sha" "$since" "$told" "$phoned" "$name" "$q" >> "$tmp"
  done <<<"$ASK_ROWS"
  mv "$tmp" "$ASKING"
  return 0
}

# ------------------------------------------- relaunch after a checkpoint
# A LANE AT ITS CONTEXT CAP writes `resume here (rN)` into its handover and
# stops: the window is spent and a fresh one is to be opened from the file.
# MEASURED 2026-12-05: nobody did until an orchestrator wrote the -rN
# schedule entry by hand. relaunch_judge decides (in the session loop);
# relaunch_pass writes the entry and closes the old window.
RELAUNCHED="$STATE_DIR/relaunched.tsv"   # lane, run, when
RELAUNCH_ROWS=""

# The newest run a handover asks for: the highest N of `resume here (rN`.
# Sets RL_N and RL_LINE. A plain `resume here:` line (every lane keeps one as
# its hourly note) is not a request.
relaunch_asked() {
  local f="$HANDOVERS/STATUS-$1.md" line n
  RL_N=0; RL_LINE=""
  [ -f "$f" ] || return 1
  while IFS= read -r line; do
    [[ "$line" =~ [Rr][Ee][Ss][Uu][Mm][Ee]\ [Hh][Ee][Rr][Ee]\ *\([Rr]([0-9]{1,3}) ]] || continue
    n=$(( 10#${BASH_REMATCH[1]} ))
    [ "$n" -gt "$RL_N" ] && { RL_N="$n"; RL_LINE="${line:0:300}"; }
  done < <(grep -i 'resume here' "$f" 2>/dev/null)
  [ "$RL_N" -gt 0 ]
}

# relaunch_judge LANE STATE IDLE CTX TAGS TEXT -> 0 with RL_VERDICT=go|max.
# EVERY CONDITION HERE GUARDS A WINDOW BEING CLOSED, so a doubt is a no:
#   a spent window: idle for RELAUNCH minutes, nothing running, nothing asked,
#     and either the CHECKPOINT marker or a context over WATCHDOG_FRESH_CTX;
#   a request this run did not already answer: N above the run its own entry
#     is (`...-rK.md`; any other name is run 1);
#   nobody else on it: no pending entry for the lane, no -rN entry already;
#   an entry to copy, without `relaunch: off`.
relaunch_judge() {
  local lane="$1" st="$2" idle="$3" ctx="$4" tags="$5" text="$6" src cur=1 f count
  RL_VERDICT=""; RL_SRC=""; RL_OUT=""
  [ "$RELAUNCH" != off ] && [ -d "$SCHEDULES" ] || return 1
  case "$st" in idle|handed-off|stalled|stranded|orchestrating) ;; *) return 1 ;; esac
  [ "$idle" -ge $(( RELAUNCH * 60 )) ] 2>/dev/null || return 1
  [[ ",$tags," == *",asking,"* ]] && return 1
  [ -f "$HANDOVERS/STATUS-$lane.md" ] || return 1
  relaunch_asked "$lane" || return 1
  at_cap_checkpoint "$lane" || [ "$ctx" -ge "${WATCHDOG_FRESH_CTX:-150000}" ] 2>/dev/null || return 1
  src="$(tree_field "$lane" 6)"
  case "$src" in *.md) ;; *) return 1 ;; esac
  [ -f "$SCHEDULES/$src" ] || return 1
  [[ "$src" =~ -r([0-9]+)\.md$ ]] && cur=$(( 10#${BASH_REMATCH[1]} ))
  [ "$RL_N" -gt "$cur" ] || return 1
  [ "$(sched_field "$SCHEDULES/$src" relaunch)" != off ] || return 1
  for f in "$SCHEDULES"/*.md; do
    [ -f "$f" ] || continue
    [ "$(sched_field "$f" status)" = pending ] && [ "$(sched_slug "$f")" = "$lane" ] && return 1
  done
  RL_OUT="${src%.md}"
  [[ "$RL_OUT" =~ ^(.*)-r[0-9]+$ ]] && RL_OUT="${BASH_REMATCH[1]}"
  RL_OUT="$RL_OUT-r$RL_N.md"
  [ ! -e "$SCHEDULES/$RL_OUT" ] || return 1
  grep -q "esc to interrupt" <<<"$text" && return 1
  pane_footer_busy "$text" && return 1
  prompt_scan "$text" && return 1
  RL_SRC="$src"
  count="$(awk -F'\t' -v l="$lane" -v since=$(( $(date +%s) - 1209600 )) '$1==l && $3>since' "$RELAUNCHED" 2>/dev/null | grep -c '')"
  if [ "$count" -ge "$RELAUNCH_MAX" ]; then RL_VERDICT=max; else RL_VERDICT=go; fi
  return 0
}

# The -rN entry: the source's header as a new pending entry (no after:, it has
# run), the body prefixed with where to continue.
relaunch_write() {
  local lane="$1" src="$SCHEDULES/$2" out="$SCHEDULES/$3" n="$4" line="$5"
  {
    awk '/^---$/ { exit }
         /^(at|status|after|launched|created|title|slug|replaces|resume):/ { next }
         NF { print }' "$src"
    printf 'at: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf 'title: %s-r%s\n' "$lane" "$n"
    printf 'slug: %s\n' "$lane"
    printf 'status: pending\n'
    printf 'created: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf 'launched:\n'
    printf -- '---\n'
    printf '[muxtopus relaunch] You are lane %s, run r%s: the previous window stopped at its context cap and was closed. Read your handover {{HANDOVER}} FIRST and continue from its newest "resume here (r%s)" lines, which begin:\n' "$lane" "$n" "$n"
    printf '  %s\n' "$line"
    printf 'Check git status and git log before changing anything. The original brief follows.\n'
    printf '[end of relaunch note]\n\n'
    sched_body "$src" | awk '/^\[muxtopus relaunch\]/ { skip = 1 }
                             skip { if ($0 == "[end of relaunch note]") { skip = 0; gap = 1 } next }
                             gap && $0 == "" { gap = 0; next }
                             { gap = 0; print }'
  } > "$out.tmp" && mv -f "$out.tmp" "$out"
}

relaunch_pass() {
  local enabled="$1" lane pane n src out cwd name line wid
  [ -n "$RELAUNCH_ROWS" ] || return 0
  while IFS=$'\t' read -r lane pane n src out cwd name line; do
    [ -n "$lane" ] || continue
    if [ "$DRY" = 1 ]; then echo "WOULD-RELAUNCH $lane as $out and close $name (pane $pane)"; continue; fi
    [ "$enabled" = 1 ] || continue
    # By list, never display-message: that answers for the CURRENT window
    # when the pane is gone, and this one is about to be killed.
    wid="$(mux_tmux list-panes -a -F '#{pane_id} #{window_id}' 2>/dev/null | awk -v p="$pane" '$1==p {print $2}')"
    [ -n "$wid" ] || continue
    # What the old window left uncommitted is committed before it goes.
    wip_commit_logged "$lane" "$cwd" "at its context cap, before its relaunch"
    relaunch_write "$lane" "$src" "$out" "$n" "$line" || { log "relaunch $lane: could not write $out -- the window stays"; continue; }
    printf '%s\t%s\t%s\n' "$lane" "$n" "$(date +%s)" >> "$RELAUNCHED"
    if mux_tmux kill-window -t "$wid" 2>/dev/null; then
      awk -F'\t' -v p="$pane" '$3 != p' "$STATUS" > "$STATUS.rl" && mv -f "$STATUS.rl" "$STATUS"
      log "relaunch $lane: wrote $out (from $src) and closed $name ($wid, pane $pane) -- its handover asks for r$n"
    else
      log "relaunch $lane: wrote $out (from $src); could NOT close $name ($wid)"
    fi
  done <<<"$RELAUNCH_ROWS"
  return 0
}

# --health: THE SAME VERDICTS, ONCE, for a person or an orchestrator. Reads
# what the last pass published (and walks the process tree for the slots),
# sends nothing and writes nothing. Exit 0 when all is well, 1 when not.
report_health() {
  local now hb age kind key name pane parent minage detail first last state n=0 rows=""
  now="$(date +%s)"
  proc_scan
  tag_prio_map
  report_collect "$now"
  echo "# account=$MUX_LABEL report=$REPORT stall=${STALL_MIN}m repeat=${REPORT_REPEAT_MIN}m e2e=${REPORT_E2E_MIN}m memory=${REPORT_MEM_MIN}m nudge=$NUDGE_STALLED close-finished=$CLOSE_FINISHED lost-run-nudge=$LOST_NUDGE lost-run-retries=$LOST_RETRIES lost-run-cooldown=${LOST_RENUDGE_MIN}m"
  # The lane hosts: up or not, their lanes, how old their last status is.
  local lh lf hcol=""
  [ -n "$(lane_hosts)" ] && hcol=1
  for lh in $(lane_hosts); do
    lf="$HOSTS_DIR/$lh/status.tsv"
    if [ -f "$lf" ]; then
      echo "# host=$lh lanes=$(mux_host_get "$lh" lanes 0) sessions=$(grep -c '' "$lf") status=$(( now - $(stat -c %Y "$lf") ))s old$([ -n "$(find "$lf" -mmin -$(( (INTERVAL * 3 + 59) / 60 + 1 )))" ] || echo ' (too old to judge: its lanes are not reported)')"
    else
      echo "# host=$lh lanes=$(mux_host_get "$lh" lanes 0): no status from it yet"
    fi
    host_health_row "$lh"
  done
  hb=""; [ -f "$HEARTBEAT" ] && read -r hb _ < "$HEARTBEAT"
  case "$hb" in ''|*[!0-9]*) age=-1 ;; *) age=$(( now - hb )) ;; esac
  if [ "$age" -lt 0 ] || [ "$age" -gt $(( INTERVAL * 2 + 15 )) ]; then
    rows+="watchdog"$'\t'"-"$'\t'"${hcol:+local}"$'\t'"-"$'\t'"-"$'\t'"-"$'\t'"$([ "$age" -lt 0 ] && echo 'has never run' || echo "last pass $(dur_hm "$age") ago: not running")"$'\n'
    n=$(( n + 1 ))
  fi
  local -A first_of=() last_of=()
  if [ -f "$REPORTS" ]; then
    while IFS=$'\t' read -r key first last; do
      [ -n "$key" ] && { first_of[$key]="$first"; last_of[$key]="$last"; }
    done < "$REPORTS"
  fi
  while IFS=$'\t' read -r kind key name pane parent minage detail; do
    [ -n "$kind" ] || continue
    [ "$parent" = - ] && parent=""
    first="${first_of[$key]:-$now}"; last="${last_of[$key]-}"
    if [ "$kind" = lost ]; then
      state="the lane's"
    elif [ -z "$parent" ] && ! report_phone_kind "$kind"; then
      state="phone has it"
    elif [ $(( now - first )) -lt "$minage" ]; then
      state="in $(dur_hm $(( minage - now + first )))"
    elif [ -n "$last" ]; then
      state="$(date -d "@$last" '+%H:%M' 2>/dev/null)"
    else
      state="next pass"
    fi
    rows+="$kind"$'\t'"$name"$'\t'"${hcol:+$(case "$kind:$pane" in unit:*) key="${key#unit:}"; echo "${key%%:*}" ;; *:*:%*) echo "${pane%%:*}" ;; *) echo local ;; esac)}"$'\t'"${parent:--}"$'\t'"$(dur_hm $(( now - first )))"$'\t'"$state"$'\t'"$detail"$'\n'
    n=$(( n + 1 ))
  done <<<"$REPORT_ROWS"
  if [ "$n" = 0 ]; then
    echo "all good: no stalled, finished, prompting or limit-stuck lane, no long e2e hold, no long memory hold, no lost run"
    return 0
  fi
  # The HOST column only with lane hosts; without, it is dropped whole.
  { printf 'KIND\tWINDOW\t%sPARENT\tFOR\tREPORTED\tDETAIL\n' "${hcol:+HOST$'\t'}"; printf '%s' "$rows"; } \
    | { if [ -n "$hcol" ]; then cat; else sed 's/\t\t/\t/'; fi; } | column -t -s $'\t'
  return 1
}

# ------------------------------------------------------------ other hosts
# LANES ON ANOTHER MACHINE (docs/pc-host.md, "Lanes on the pc host"). A host in
# hosts.conf with `lanes = N` runs muxtopus of its own -- tmux, claude, a
# watchdog -- and THIS daemon stays the one scheduler: an entry whose host is
# that machine is HANDED to it when it comes due (host_handoff: the entry
# copied there, due now, its watchdog woken), and that machine's own launcher
# opens the window, with the same templates and the same code as here. Each
# pass this daemon then brings back what it needs to see the lane as one of
# its own (hosts_pass): the host's status.tsv and tree.tsv, its stats ledger,
# and the handover folder, kept the same on both sides (muxhosts.py sync).
#
# THE SAME LAYOUT ON BOTH. The far account has this HOME (lib/e2e-pc.sh
# checks it), and muxtopus there is installed at the same path with the
# same profile, so every path below -- the state folder, the schedules, the
# handovers, the checkout -- is the same relative to HOME there.
#
# A PANE THERE IS WRITTEN <host>:%N, here and everywhere this daemon keeps
# one (the tree, the reports). A bare %N is this machine's: the two tmux
# servers number their panes independently, and a report typed into "%12"
# here when it meant the pc's %12 would be read by the wrong session as its
# own instruction. pane_tmux runs tmux where the pane is.
# shellcheck source=lib/hosts.sh
. "$WD_SRC/lib/hosts.sh"
HOSTS_DIR="$STATE_DIR/hosts"
# The far side's folders: these, relative to HOME.
rel_home() { case "$1" in "$HOME"/*) printf '%s' "${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }
# The same place as the far shell names it, double-quoted: "$HOME/<rel>" for
# a path under HOME (that account's HOME, which is ours), the path itself for
# one outside it (an install in /opt is at /opt there too).
far_path() { case "$1" in "$HOME"/*) printf '"$HOME/%s"' "${1#"$HOME"/}" ;; *) printf '"%s"' "$1" ;; esac; }

# Hosts that take lanes: `lanes` > 0 in hosts.conf.
lane_hosts() {
  local h n
  for h in $(mux_host_names); do
    # [local] is THIS machine (its lane_env): never a host to reach by ssh,
    # whatever it says about lanes.
    [ "$h" = local ] && continue
    n="$(mux_host_get "$h" lanes 0)"
    case "$n" in ''|*[!0-9]*|0) ;; *) printf '%s\n' "$h" ;; esac
  done
}

# Is HOST up (one ssh call over its control socket), remembered for a minute
# when it is not -- a sleeping PC costs the connect timeout, and a pass must
# not pay it for every lane. The reason is in HOST_WHY.
declare -A HOST_DOWN_UNTIL=()
host_up() {
  local h="$1" now; now="$(date +%s)"
  HOST_WHY=""
  if [ "${HOST_DOWN_UNTIL[$h]:-0}" -gt "$now" ]; then HOST_WHY="$h does not answer"; return 1; fi
  if mux_host_master "$h" && "${MUX_HOST_SSH[@]}" true </dev/null 2>/dev/null; then return 0; fi
  HOST_WHY="$h does not answer"; HOST_DOWN_UNTIL[$h]=$(( now + 60 ))
  return 1
}

# WHAT THE FAR MACHINE IS: its OS, arch and HOME, in HOST_OS, HOST_ARCH and
# HOST_HOME, asked once a day and kept in $HOSTS_DIR/<host>/probe. Two things
# hang on it (docs/mac-host.md):
#   - a Darwin host's login shell is zsh, which cannot source profile.sh, so
#     host_sh hands it the command inside `bash -c` (Homebrew's bash, which
#     lib/mac-host-setup.sh put on the PATH every ssh command gets);
#   - a Mac's HOME is /Users/<name>, never this machine's /home/<name>, so a
#     path under HOME is translated on the way there (far_abs: the handed-
#     over entry, the handover folder the sync keeps equal). Everything else
#     already names the far side relative to its HOME (rel_home, far_path).
# A Linux host with this HOME -- every pc host so far -- probes as exactly
# that, and nothing it is sent changes. A probe that fails leaves all three
# empty, which every caller reads as "the same as here": what this daemon did
# before it asked.
host_probe() {
  local h="$1" f="$HOSTS_DIR/$1/probe"
  HOST_OS=""; HOST_ARCH=""; HOST_HOME=""
  if [ ! -s "$f" ] || [ -z "$(find "$f" -mmin -1440 2>/dev/null)" ]; then
    mux_host_ssh "$h" || return 1
    mkdir -p "${f%/*}"
    # POSIX sh on purpose: on a Mac this runs in zsh, before any bash.
    if "${MUX_HOST_SSH[@]}" 'printf "os=%s\narch=%s\nhome=%s\n" "$(uname -s)" "$(uname -m)" "$HOME"' \
         </dev/null > "$f.tmp" 2>/dev/null && grep -q '^os=.' "$f.tmp" && grep -q '^home=/' "$f.tmp"; then
      mv "$f.tmp" "$f"
    else
      rm -f "$f.tmp"; [ -s "$f" ] || return 1
    fi
  fi
  HOST_OS="$(sed -n 's/^os=//p' "$f")"; HOST_ARCH="$(sed -n 's/^arch=//p' "$f")"; HOST_HOME="$(sed -n 's/^home=//p' "$f")"
  return 0
}

# A path here, as the same place is spelled on HOST (call host_probe first):
# under this HOME it moves to the far HOME, anything else stays.
far_abs() {
  case "$1" in
    "$HOME"/*) [ -n "${HOST_HOME:-}" ] && printf '%s' "$HOST_HOME/${1#"$HOME"/}" || printf '%s' "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

# One command on HOST, with its muxtopus loaded: the far profile.sh, so
# mux_tmux there names ITS tmux socket.
host_sh() {
  local h="$1" cmd; shift
  mux_host_ssh "$h" || return 1
  cmd=". $(far_path "$SCRIPT_DIR/profile.sh") >/dev/null 2>&1; $*"
  host_probe "$h" >/dev/null 2>&1
  # zsh's $'...' quoting is bash's, so %q survives the far shell's parse.
  [ "$HOST_OS" = Darwin ] && cmd="exec bash -c $(printf '%q' "$cmd")"
  mux_host_ssh "$h"
  "${MUX_HOST_SSH[@]}" "$cmd" </dev/null
}

# --health's SECOND LINE for a lane host, asked of it live (one ssh call):
#   #   mac1: up, Darwin arm64, 58 of 64 GB free, lanes 1 of 4 in use; bash 5.3.20 tmux 3.8 ...
# The command is POSIX sh, because a Mac runs it in zsh, and it reads memory
# the way that machine can: MemAvailable on Linux, free + inactive +
# speculative pages on a Mac (muxproc.py says why those three). A tool it
# cannot find is `-`, which is the answer to "why does nothing launch there".
# AUTH: does claude there answer at all -- `claude -p` with a one-word
# prompt on the smallest model, its exit code and nothing else, so no reply,
# account or credential is ever printed. It runs as a lane does there (the
# ssh command's shell reads the same environment files a lane's zsh does).
# A real request costs a little, so one answer is kept an hour in
# ~/.cache/muxtopus-auth (an epoch and an exit code, nothing more).
HOST_HEALTH_SH='printf "os=%s %s\n" "$(uname -s)" "$(uname -m)"
af="$HOME/.cache/muxtopus-auth"; now="$(date +%s)"; at=0; rc=""
[ -r "$af" ] && read -r at rc < "$af"
if ! command -v claude >/dev/null 2>&1; then printf "auth=-\n"
else
  if [ -z "$rc" ] || [ $(( now - ${at:-0} )) -gt 3600 ]; then
    # Two spelled-out calls, not "$to claude": zsh does not split an
    # unquoted variable, so "timeout 120" would be one command name.
    if command -v timeout >/dev/null 2>&1; then
      (cd "$HOME" && timeout 120 claude -p --model haiku "Reply with the single word ok." </dev/null >/dev/null 2>&1); rc=$?
    else
      (cd "$HOME" && claude -p --model haiku "Reply with the single word ok." </dev/null >/dev/null 2>&1); rc=$?
    fi
    at="$now"; mkdir -p "$HOME/.cache"; printf "%s %s\n" "$at" "$rc" > "$af"
  fi
  printf "auth=%s %s\n" "$rc" "$(( (now - at) / 60 ))"
fi
for t in bash tmux node claude git rsync flock python3; do
  if command -v "$t" >/dev/null 2>&1; then
    if [ "$t" = tmux ]; then v="$(tmux -V 2>/dev/null)"; else v="$("$t" --version 2>&1 | head -1)"; fi
    v="$(printf "%s" "$v" | grep -oE "[0-9]+(\.[0-9]+)+" | head -1)"; printf "%s=%s\n" "$t" "${v:-?}"
  else printf "%s=-\n" "$t"; fi
done
if [ -r /proc/meminfo ]; then
  awk "/^MemTotal:/{t=\$2} /^MemAvailable:/{a=\$2} END{printf \"mem=%d %d\\n\", a/1048576, t/1048576}" /proc/meminfo
else
  vm_stat | awk -v p="$(sysctl -n hw.pagesize)" -v t="$(sysctl -n hw.memsize)" "/^Pages free:/{f=\$3} /^Pages inactive:/{i=\$3} /^Pages speculative:/{s=\$3} END{printf \"mem=%d %d\\n\", (f+i+s)*p/1073741824, t/1073741824}"
fi'
host_health_row() {
  local h="$1" out os mem auth tools="" t v cap n=0 f="$HOSTS_DIR/$1/status.tsv"
  cap="$(mux_host_get "$h" lanes 0)"
  [ -f "$f" ] && n="$(awk -F'\t' '$2 != "status" && $2 != "-"' "$f" | grep -c '')"
  if ! host_up "$h" || ! out="$("${MUX_HOST_SSH[@]}" "$HOST_HEALTH_SH" </dev/null 2>/dev/null)" || [ -z "$out" ]; then
    echo "#   $h: does not answer (lanes $n of $cap in use at its last status)"
    return 0
  fi
  os="$(sed -n 's/^os=//p' <<<"$out")"
  mem="$(sed -n 's/^mem=//p' <<<"$out")"
  for t in bash tmux node claude git rsync flock python3; do
    v="$(sed -n "s/^$t=//p" <<<"$out")"; tools+=" $t ${v:--}"
  done
  auth="$(sed -n 's/^auth=//p' <<<"$out")"
  case "$auth" in
    '') auth="claude auth unknown" ;;
    -) auth="no claude" ;;
    "0 "*) auth="claude signed in (claude -p ok, ${auth#* }m ago)" ;;
    *) auth="claude NOT signed in (claude -p exit ${auth%% *}, ${auth#* }m ago)" ;;
  esac
  echo "#   $h: up, ${os:-?}, $(if [ -n "$mem" ]; then echo "${mem% *} of ${mem#* } GB free"; else echo "memory unknown"; fi), lanes $n of $cap in use, $auth;$tools"
}

# tmux where PANE is: `pane_tmux %3 capture-pane -p` here, `pane_tmux pc:%3 ...`
# on pc. The pane goes in as the -t of the subcommand.
pane_tmux() {
  local pane="$1" sub="$2"; shift 2
  case "$pane" in
    *:%*) host_sh "${pane%%:*}" "mux_tmux $sub -t ${pane#*:} $(printf '%q ' "$@")" ;;
    *) mux_tmux "$sub" -t "$pane" "$@" ;;
  esac
}

# Which host an entry runs on: its own `host:` (local, or a name), else
# MUXTOPUS_LANE_HOST -- a name, or name:held for "there while this machine's
# memory guard holds launches, here otherwise". Called after mem_check.
sched_host() {
  local h; h="$(sched_field "$1" host)"
  [ -n "$h" ] || h="${MUXTOPUS_LANE_HOST:-}"
  case "$h" in
    ''|-|local) printf 'local' ;;
    *:held) if [ "${MEM_HELD:-0}" = 1 ]; then printf '%s' "${h%:held}"; else printf 'local'; fi ;;
    *) printf '%s' "$h" ;;
  esac
}

# A HOST THAT NEVER TAKES A LANE. MEASURED 2026-12-05: entries sat `held:
# deck takes no lanes` with nothing said when they were written. A named host
# takes lanes only with `lanes =` above 0 in hosts.conf; this machine takes
# them unless its own [local] section says `lanes = 0`. 0 when HOST is such a
# host, with HOST_WHY naming the ones that do take lanes.
host_refuses_lanes() {
  local h="$1" cap n valid=""
  cap="$(mux_host_get "$h" lanes)"
  if [ "$h" = local ]; then
    [ "$cap" = 0 ] || return 1
  else
    case "$cap" in ''|*[!0-9]*|0) ;; *) return 1 ;; esac
  fi
  [ "$(mux_host_get local lanes)" = 0 ] || valid="local"
  for n in $(mux_host_names); do
    [ "$n" = local ] && continue
    case "$(mux_host_get "$n" lanes)" in ''|*[!0-9]*|0) ;; *) valid+="${valid:+, }$n" ;; esac
  done
  HOST_WHY="$([ "$h" = local ] && printf 'this machine' || printf '%s' "$h") takes no lanes (lanes = in hosts.conf); hosts that do: ${valid:-none}"
  return 0
}

# May HOST take one more lane now? 0, or 1 with HOST_WHY. Its lanes are the
# claude sessions in its last status.tsv (the dashboard window aside).
host_capacity() {
  local h="$1" cap n f="$HOSTS_DIR/$1/status.tsv"
  cap="$(mux_host_get "$h" lanes 0)"
  case "$cap" in ''|*[!0-9]*|0) HOST_WHY="$h takes no lanes (lanes = in hosts.conf)"; return 1 ;; esac
  host_up "$h" || return 1
  n=0; [ -f "$f" ] && n="$(awk -F'\t' '$2 != "status" && $2 != "-"' "$f" | grep -c '')"
  if [ "$n" -ge "$cap" ]; then HOST_WHY="$h runs $n of its $cap lanes"; return 1; fi
  return 0
}

# HAND AN ENTRY OVER. The copy is due NOW and carries no host: this daemon
# judged it, and the far one must not hand it back. It KEEPS its after: --
# the handovers are the same folder on both machines (muxhosts.py sync), so
# the launching host checks the chain again right before it launches, and a
# hold that lifts cannot start a whole chain at once. It is the far watchdog's launch from there on;
# this entry is marked launched, with host: set, and the tree gets the row
# its pane fills in once the far tree has it (hosts_pass).
host_handoff() {
  local f="$1" h="$2" why="$3" name tmp sched_rel slug parent p
  name="$(basename "$f")"
  sched_rel="$(rel_home "$SCHEDULES")"
  if ! host_sh "$h" "[ -f $(far_path "$STATE_DIR/enabled") ] && mux_tmux has-session -t \"=\$MUX_TMUX\"" >/dev/null 2>&1; then
    sched_note "$f" held "held: $h is up, but its muxtopus session or armed watchdog is not (start muxtopus there)"
    return 1
  fi
  tmp="$(mktemp "$STATE_DIR/handoff.XXXXXX")" || return 1
  awk -v at="$(date '+%Y-%m-%d %H:%M')" -v from="$(hostname -s 2>/dev/null || echo here)" '
    !hdr { print; next }
    /^---$/ { print "handed-from: " from; hdr = 0; print; next }
    /^(host|status|at|launched|slug|lane-env): / { next }
    { print }
    END { }
    BEGIN { hdr = 1 }' "$f" > "$tmp"
  # status and at go first, as a hand-written entry has them.
  # The slug PINNED to this daemon's: the far one derives it the same way,
  # but the handover path both sides use is built from it, and a lane named
  # differently there would write a file nothing here watches.
  sed -i "1i slug: $(sched_slug "$f")" "$tmp"
  # THE HOST'S LANE ENVIRONMENT TRAVELS WITH THE COPY ([<host>] lane_env,
  # decided here against this body; the far launcher expands and applies it).
  # A far muxtopus that predates it would launch the lane WITHOUT it -- the
  # sign-in it exists to keep out, back in -- so such a host is not handed
  # the entry at all: held, saying what to update. Fail closed: it is a
  # security setting, and "it launched, just without the setting" is the
  # silent kind of wrong.
  if lane_env_decide "$h" "$f"; then
    if ! host_sh "$h" "grep -q '^lane_env_for_launch()' $(far_path "$SCRIPT_DIR/claude-watchdog.sh")" >/dev/null 2>&1; then
      rm -f "$tmp"
      sched_note "$f" held "held: [$h] has lane_env, and $h's muxtopus does not apply it (update muxtopus there)"
      return 1
    fi
    sed -i "1i lane-env: $(printf '%s' "$LANE_ENV_PAIRS" | paste -sd' ')" "$tmp"
    log "schedule $name: lane env for $h: $(printf '%s' "$LANE_ENV_PAIRS" | sed 's/=.*//' | paste -sd' ') -- $LANE_ENV_WHY"
  else
    [ "$LANE_ENV_WHY" = "no lane_env in hosts.conf [$h]" ] || log "schedule $name: no lane env for $h -- $LANE_ENV_WHY"
  fi
  while IFS= read -r p; do [ -n "$p" ] && log "schedule $name: lane env for $h: ignored $p"; done <<<"$LANE_ENV_BAD"
  sed -i "1i status: pending" "$tmp"; sed -i "1i at: $(date '+%Y-%m-%d %H:%M')" "$tmp"
  # A FAR HOME OF ITS OWN (a Mac): the entry's paths under this HOME -- its
  # cwd:, the handover and brief paths its text names -- are written as the
  # far machine spells them, or the lane would start in, and report to, a
  # folder that does not exist there. A host with this HOME is sent the
  # entry as it was.
  host_probe "$h" >/dev/null 2>&1
  if [ -n "$HOST_HOME" ] && [ "$HOST_HOME" != "$HOME" ]; then
    local hq fq
    hq="$(printf '%s' "$HOME/" | sed 's/[][\\/.*^$|]/\\&/g')"; fq="$(printf '%s' "$HOST_HOME/" | sed 's/[\\/&|]/\\&/g')"
    sed -i "s|$hq|$fq|g" "$tmp"
  fi
  mux_host_ssh "$h"
  local rsh; rsh="$(printf '%q ' "${MUX_HOST_SSH[@]:0:${#MUX_HOST_SSH[@]}-1}")"
  if ! { "${MUX_HOST_SSH[@]}" "mkdir -p $(printf %q "$sched_rel")/templates" </dev/null \
         && { [ ! -d "$SCHEDULES/templates" ] || rsync -a -e "$rsh" "$SCHEDULES/templates/" "${MUX_HOST_SSH[-1]}:$sched_rel/templates/"; } \
         && rsync -a -e "$rsh" "$tmp" "${MUX_HOST_SSH[-1]}:$sched_rel/$name"; } >/dev/null 2>&1; then
    rm -f "$tmp"
    sched_note "$f" held "held: could not copy the entry to $h"
    return 1
  fi
  rm -f "$tmp"
  host_sh "$h" "$(far_path "$SCRIPT_DIR/claude-watchdog.sh") --nudge" >/dev/null 2>&1
  sched_mark "$f" launched
  if grep -q '^host: ' <(sed '/^---$/q' "$f"); then sed -i "0,/^host: .*/s//host: $h/" "$f"
  else sed -i "0,/^---$/s//host: $h\n---/" "$f"; fi
  slug="$(sched_slug "$f")"; parent="$(sched_parent "$f")"
  tree_record "$slug" "$parent" "$h:-" "$h:-" "$f"
  log "schedule $name: handed to $h (its watchdog opens the window) slug=$slug${parent:+ parent=$parent} -- ${why:-due}"
  return 0
}

# THE WATCHED UNITS: for each systemd unit hosts.conf names in `watch_units`
# ([local] for this machine, a lane host's section for that host), how many
# runs IN A ROW have failed, read from that machine's user journal. One line a
# unit into units.tsv -- $STATE_DIR/units.tsv here, $HOSTS_DIR/<host>/ for a
# host -- which report_collect reads, so --health answers from it too:
#   unit <TAB> failed-in-a-row <TAB> first-failure <TAB> last-success <TAB> last error line <TAB> running-since
# Times are epochs or `-`. A run is systemd's own verdict on it: "Failed with
# result" is a failure, "Deactivated successfully" or "Finished" a success,
# which resets the count. The error is the last line the run itself wrote that
# reads like one (git's `fatal:` beats its `error:` summary only by coming
# first, so the last `fatal:`, else the last `error`, else the exit line).
# RUNNING-SINCE is a run started and not yet judged: the count is still the
# last finished runs', and the report says one is under way -- the poll this
# was written for runs for hours once its fetch works again, and "failed 196
# runs" with nothing more would read as still broken.
# POSIX sh and awk, because a Mac runs it in zsh; a machine with no
# journalctl gets a row of `-`, which reports nothing -- not a zero, which
# would read as "fine".
UNITS_EVERY_MIN=5     # the journal is read this often, not every pass
UNITS_STALE_MIN=30    # a units.tsv older than this is not judged
UNITS_DAYS=7          # how far back the journal is read
UNITS_PROBE='for u in "$@"; do
  case "$u" in *.*) svc="$u" ;; *) svc="$u.service" ;; esac
  if ! command -v journalctl >/dev/null 2>&1; then printf "%s\t-\t-\t-\tno journalctl\t-\n" "$u"; continue; fi
  journalctl --user -u "$svc" -o short-unix --no-pager --since "-'"$UNITS_DAYS"' days" 2>/dev/null | awk -v u="$u" -v svc="$svc" '"'"'
    { t = int($1); p = $3; sub(/\[.*/, "", p); sub(/:$/, "", p); m = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", m)
      if (p != "systemd") { last = m; if (m ~ /^fatal:/) fat = m; else if (m ~ /[Ee]rror/) er = m; next }
      if (index(m, "Starting ") == 1) { last = ""; fat = ""; er = ""; ex = ""; run = t; next }
      if (index(m, svc ": Main process exited") == 1 || index(m, svc ": Control process exited") == 1) { ex = m; next }
      if (index(m, svc ": Failed with result") == 1) {
        if (!n) first = t; n++; run = 0; err = fat != "" ? fat : (er != "" ? er : (ex != "" ? ex : last)); next }
      if (index(m, svc ": Deactivated successfully") == 1 || index(m, "Finished ") == 1) { n = 0; first = 0; ok = t; err = ""; run = 0 } }
    END { gsub(/\t/, " ", err); printf "%s\t%d\t%s\t%s\t%s\t%s\n", u, n, first ? first : "-", ok ? ok : "-", err != "" ? err : "-", run ? run : "-" }'"'"'
done'

units_file() { if [ "$1" = local ]; then printf '%s' "$STATE_DIR/units.tsv"; else printf '%s' "$HOSTS_DIR/$1/units.tsv"; fi; }

units_pass() {
  local h units bad f u ok
  [ "$DRY" = 1 ] && return 0
  [ "${REPORT_UNIT_FAILS:-0}" -gt 0 ] 2>/dev/null || return 0
  for h in local $(lane_hosts); do
    f="$(units_file "$h")"
    # A unit name goes on a command line, over ssh too: only the characters
    # systemd allows in one, and anything else is dropped with a log line.
    units=""; bad=""
    for u in $(mux_host_get "$h" watch_units | tr ',' ' '); do
      if [[ "$u" =~ ^[A-Za-z0-9@_.:-]+$ ]]; then units+=" $u"; else bad+=" '$u'"; fi
    done
    if [ -z "$units" ]; then rm -f "$f"; continue; fi
    [ -f "$f" ] && [ -n "$(find "$f" -mmin -"$UNITS_EVERY_MIN" 2>/dev/null)" ] && continue
    # Said when the journal is read, not every pass.
    [ -n "$bad" ] && log "watch_units for $h:$bad not a unit name, skipped"
    mkdir -p "${f%/*}"
    if [ "$h" = local ]; then
      # shellcheck disable=SC2086 # the names were checked above
      timeout 60 sh -c "$UNITS_PROBE" sh $units > "$f.tmp" 2>/dev/null; ok=$?
    else
      host_up "$h" && mux_host_ssh "$h" || continue
      timeout 60 "${MUX_HOST_SSH[@]}" "sh -s --$units" <<<"$UNITS_PROBE" > "$f.tmp" 2>/dev/null; ok=$?
    fi
    if [ "$ok" = 0 ] && [ -s "$f.tmp" ]; then mv "$f.tmp" "$f"; else rm -f "$f.tmp"; log "watch_units on $h: the journal could not be read (rc $ok)"; fi
  done
}

# EVERY PASS, for each lane host that answers: its status, tree and stats
# ledger into $HOSTS_DIR/<host>/ (rsync -a keeps their mtimes, so a reader
# can tell how old the far pass is), the handover folder synced, the tree
# rows of its lanes given their panes there, and an entry it failed to launch
# marked failed here. A host that does not answer keeps its last files: the
# readers judge them by age, and say so.
hosts_pass() {
  local h d rsh tgt srel strel line slug wid pane f
  [ "$DRY" = 1 ] && return 0
  for h in $(lane_hosts); do
    d="$HOSTS_DIR/$h"; mkdir -p "$d"
    host_up "$h" || continue
    rsh="$(printf '%q ' "${MUX_HOST_SSH[@]:0:${#MUX_HOST_SSH[@]}-1}")"; tgt="${MUX_HOST_SSH[-1]}"
    srel="$(rel_home "$STATE_DIR")"
    strel="$(rel_home "${XDG_STATE_HOME:-$HOME/.local/state}/muxtopus/stats$MUX_SUFFIX")"
    timeout 60 rsync -a -e "$rsh" "$tgt:$srel/status.tsv" "$tgt:$srel/tree.tsv" "$tgt:$srel/heartbeat" "$d/" 2>/dev/null
    timeout 60 rsync -a -e "$rsh" "$tgt:$strel/ledger.tsv" "$d/" 2>/dev/null
    host_probe "$h" >/dev/null 2>&1
    # THE CONTROLLER'S USAGE READING goes to a host on the same account.
    if [ "$(mux_host_get "$h" usage "")" = controller ] && [ -f "$USAGE_OWN" ]; then
      timeout 60 rsync -a -e "$rsh" "$USAGE_OWN" "$tgt:$srel/usage-controller.tsv" >/dev/null 2>&1 \
        || log "host $h: could not push the usage reading"
    fi
    timeout 120 "$MUX_PYTHON" "$SCRIPT_DIR/muxhosts.py" sync "$h" "$MUX_HANDOVERS" "$d/handovers.manifest" \
      ${HOST_HOME:+--far-root "$(far_abs "$MUX_HANDOVERS")"} >> "$d/sync.log" 2>&1 || log "host $h: the handover sync failed (rc $?): $(tail -1 "$d/sync.log")"
    # Keep the log to its last thousand lines.
    [ "$(grep -c '' "$d/sync.log" 2>/dev/null)" -gt 2000 ] && { tail -1000 "$d/sync.log" > "$d/sync.log.tmp"; mv "$d/sync.log.tmp" "$d/sync.log"; }
    # The panes of its lanes, into this tree. The far rows are read by awk's
    # columns, not read's: a tab is whitespace to IFS, so a lane with no
    # parent (an empty second column) had its window id read as the parent
    # and its pane as the window -- found on the first Mac lane, which was
    # handed over without one.
    if [ -f "$d/tree.tsv" ] && [ -f "$TREE" ]; then
      while IFS=$'\t' read -r slug wid pane; do
        [ -n "$slug" ] || continue
        awk -F'\t' -v s="$slug" -v h="$h:" '$1 == s && index($3, h) == 1 {f = 1} END {exit !f}' "$TREE" || continue
        awk -F'\t' -v OFS='\t' -v s="$slug" -v w="$h:$wid" -v p="$h:$pane" \
          '$1 == s { $3 = w; $4 = p } { print }' "$TREE" > "$TREE.tmp" && mv "$TREE.tmp" "$TREE"
      done < <(awk -F'\t' -v OFS='\t' '$1 != "" {print $1, $3, $4}' "$d/tree.tsv")
    fi
    # The entries handed there in the last day: the far copy's status, when
    # it is a failure, is this entry's.
    for f in "$SCHEDULES"/*.md; do
      [ -f "$f" ] || continue
      [ "$(sched_field "$f" host)" = "$h" ] && [ "$(sched_field "$f" status)" = launched ] || continue
      [ -n "$(find "$f" -mmin -1440 2>/dev/null)" ] || continue
      line="$(host_sh "$h" "sed -n 's/^status: //p;/^---\$/q' $(far_path "$SCHEDULES/$(basename "$f")")" 2>/dev/null | head -1)"
      case "$line" in
        error|stalled)
          sched_mark "$f" "$line"
          log "schedule $(basename "$f"): $h could not launch it ($line); see its watchdog log" ;;
      esac
    done
    date +%s > "$d/seen"
  done
}

pass() {
  local enabled=0; [ -f "$ENABLED" ] && enabled=1
  local msg; msg="$(head -1 "$MSGFILE" 2>/dev/null)"; msg="${msg:-$DEFAULT_MSG}"
  local now; now="$(date +%s)"
  local tmp="$STATUS.tmp"; : > "$tmp"

  local f pid sid pane paneid ver st kind cwd tr ctx name text reset epoch state acted
  local spent rd resumed model optout idle jobid cwd turn_at said wound moptout
  local menu prev_state
  local prev lane stranded pprev since hkey limkind tags
  # Rebuilt lazily, once per pass at most, by the stranded test below.
  SCHED_NAMED=""; SCHED_UNDER=""
  SNAP_SID=(); SNAP_PID=(); SNAP_CWD=()
  BUDGET_Q=()
  TAG_WAIT=()
  ASK_ROWS=""; MENU_PANE=(); RELAUNCH_ROWS=""
  proc_scan
  tag_prio_map
  notify_begin
  # Read once per pass, not once per session: every session is judged against
  # the same account-wide figures.
  local spct wpct rkey
  spct="$(usage_val session_pct)"; wpct="$(usage_val week_pct)"
  rkey="$(usage_val session_reset_at)"
  # UNDER THE BUDGET GUARD THE WIND-DOWN JUDGES THE ESTIMATE, not the last
  # reading: a reading is up to an hour old, and the burn this guard exists
  # for crossed both bands inside fifteen minutes (see budget_check). A blind
  # guard leaves the reading exactly as before.
  budget_check
  if [ "$BUDGET" = on ] && [ -n "$BG_EST" ]; then
    spct="$BG_EST"
    [ -n "$BG_RESET_AT" ] && rkey="$BG_RESET_AT"
  fi
  for f in "$MUX_CONFIG_DIR"/sessions/*.json; do
    nudge_point   # one session's work is the most a `c` waits (see nudge_point)
    [ -f "$f" ] || continue
    pid="$(mux_json -r '.pid // empty' "$f" 2>/dev/null)"; [ -n "$pid" ] || continue
    kill -0 "$pid" 2>/dev/null || continue          # stale record, process gone
    sid="$(mux_json -r '.sessionId // empty' "$f")"
    cwd="$(mux_json -r '.cwd // empty' "$f")"
    pane="$(mux_json -r '.tmux // empty' "$f")"
    ver="$(mux_json -r '.version // "?"' "$f")"
    st="$(mux_json -r '.status // "?"' "$f")"
    kind="$(mux_json -r '.kind // "?"' "$f")"
    [ -n "$sid" ] || continue
    # claude-usage.sh's throwaway probe lives in its own tmux session. It is a
    # real claude process, so it would otherwise be listed and -- worse -- be
    # eligible for a restart prompt, turning a read-only measurement into a
    # session that spends tokens.
    case "$pane" in cc-usage:*|cc-usage-*:*) continue ;; esac

    paneid="${pane##*.}"                            # claude:@1.%1 -> %1
    if [ -n "$paneid" ]; then
      SNAP_SID[$paneid]="$sid"; SNAP_PID[$paneid]="$pid"; SNAP_CWD[$paneid]="$cwd"
    fi
    ctx=0; spent=0; rd=0; model="-"
    if tr="$(transcript_of "$sid")"; then
      ctx="$(context_tokens "$tr")"
      read -r spent rd < <(token_totals "$sid" "$tr")
      model="$(model_of "$tr")"
    fi
    ctx="${ctx:-0}"; spent="${spent:-0}"; rd="${rd:-0}"; model="${model:--}"
    # Seconds since this session last wrote a turn. The transcript's mtime is
    # the cheapest honest answer, and it separates "quiet because it finished"
    # from "quiet because it stalled" at a glance.
    # The same read gives SAID, the last thing it said: `-` with no
    # transcript (a background job, a plain shell) -- never an empty field.
    idle=-1; said="-"; turn_at=""
    if [ -n "${tr:-}" ] && [ -f "${tr:-}" ]; then
      last_turn "$tr"
      turn_at="$TURN_AT"; said="$TURN_SAID"
      [ -n "$turn_at" ] && idle=$(( now - turn_at ))
    fi
    resumed="$(last_resumed "$sid")"
    optout=0; grep -qxF "$sid" "$OPTOUT" 2>/dev/null && optout=1
    moptout=0; grep -qxF "$sid" "$MON_OPTOUT" 2>/dev/null && moptout=1

    name="-"; text=""; jobid=""
    if [ -n "$paneid" ]; then
      name="$(mux_tmux display-message -p -t "$paneid" '#{window_name}' 2>/dev/null || echo -)"
      text="$(mux_tmux capture-pane -p -t "$paneid" 2>/dev/null || true)"
    elif [ "$kind" = bg ]; then
      # A background job has no terminal at all: no pane to read a limit banner
      # from and none to type into, so it can never be restarted from here. It
      # does carry a descriptive name and a job id, which are the two things
      # that make it findable -- `claude attach <jobid>` is how you reach it.
      name="$(mux_json -r '.name // "(background)"' "$f")"
      [ ${#name} -gt 28 ] && name="${name:0:27}…"
      jobid="$(mux_json -r '.jobId // empty' "$f")"
    fi

    state="idle"; reset="-"; epoch=""; limkind=""
    # "esc to interrupt" is the TUI's own marker for a turn in flight. Never
    # type into a window that is working -- the keystrokes would land in
    # whatever prompt it is composing.
    if grep -q "esc to interrupt" <<<"$text"; then
      state="working"
    elif grep -q "hit your session limit" <<<"$text"; then
      limkind=session
      # THE MINUTES ARE OPTIONAL. A limit that resets on the hour prints
      # "resets 7pm" with no ":00", and requiring H:MM here meant the reset
      # never parsed, the state never left "limited", and every window that hit
      # an on-the-hour limit sat parked for hours -- while off-hour ones
      # ("resets 12:40pm") resumed correctly, which is what hid it. That is the
      # exact failure this whole file exists to prevent.
      reset="$(grep -oiE 'resets [0-9]{1,2}(:[0-9]{2})? ?[ap]m' <<<"$text" | tail -1 | awk '{print $2 $3}')"
      if [ -n "$reset" ]; then
        epoch="$(reset_epoch "$reset")"
        if [ -n "$epoch" ] && [ "$now" -ge $(( epoch + GRACE )) ]; then
          state="due"
        else
          state="limited"
        fi
      else
        state="limited"
      fi
    elif limit_scan "$text" "$said" "${turn_at:-}" "$now"; then
      # THE LIMITS THE SESSION TEST ABOVE NEVER SAW (limit_scan): a weekly
      # or a model limit, or a turn that ENDED by saying the limit was
      # reached. All of them used to read as `idle`, so nothing restarted
      # them -- see limit_scan for the measurement.
      reset="$LIM_RESET"; epoch="$LIM_EPOCH"
      state="limited"
      [ "$LIM_DUE" = 1 ] && state="due"
      limkind="$LIM_KIND"
      if [ "$limkind" = said ]; then
        limkind=session
        [ "${wpct%%.*}" -ge 100 ] 2>/dev/null && limkind=week
      fi
    fi

    # A QUESTION MENU (menu_scan): never `idle`, never stranded or stalled,
    # and never typed into -- an Enter would answer it.
    menu=0
    [ "$state" = idle ] && [ -n "$paneid" ] && menu_scan "$text" && menu=1

    # WHAT ITS PROCESS TREE IS DOING (window_tags): the tags, and whether a
    # tool shell the turn started is still running.
    window_tags "$pid" "$([ "$state" = working ] && echo 1)"
    TAG_WAIT[$sid]="$W_E2E_WAIT"

    # FOR THE ALERTS, from what was captured above -- no fork. A pane that
    # carries a session; an auth error or the login screen near the bottom of
    # an idle pane (anchored, so a transcript QUOTING the words is not it); a
    # limit banner, by budget.
    if [ -n "$paneid" ]; then
      NOTIFY_PANES_NOW[$paneid]="$name"
      if [ "$state" != working ]; then
        notify_scan_alerts "$text" "$name" "$state" "$reset"
      fi
    fi

    wound="$(last_wound "$sid")"
    wind_down "$sid" "$name" "$ctx" "$state" "$optout" "$spct" "$wpct" "$rkey" "$now" "$cwd"

    acted=""
    if [ "$state" = "due" ]; then
      if awk -F'\t' -v s="$sid" -v e="$epoch" '$1==s && $2==e{f=1} END{exit !f}' \
           "$PROMPTED" 2>/dev/null; then
        acted="already-prompted"; state="limited"
      elif [ "$optout" = 1 ]; then
        acted="opted-out"
      elif [ "$enabled" != 1 ]; then
        acted="watchdog-off"
      elif [ "$DRY" = 1 ]; then
        acted="WOULD-PROMPT"
      elif [ "$BUDGET" = on ]; then
        # Served after the scan, in priority order and in waves
        # (budget_resume_wave) -- not typed into here, all at once.
        budget_queue due "$sid" "$paneid" "$epoch" "$name" "$ctx" "$cwd" "$reset"
        acted="queued"
      else
        mux_tmux send-keys -t "$paneid" "$msg" 2>/dev/null
        sleep 1
        mux_tmux send-keys -t "$paneid" Enter 2>/dev/null
        printf '%s\t%s\t%s\n' "$sid" "$epoch" "$now" >> "$PROMPTED"
        acted="prompted"; resumed="$now"
        log "prompted ${sid:0:8} in $name (pane $paneid) after reset $reset"
        state="working"
      fi
    fi

    # A HARD WIND-DOWN ARMS ITS OWN RESUME.
    #
    # The path above keys off a pane that says "hit your session limit". A
    # window wound down at band 2 was told to stop BEFORE it got there, so it
    # never prints that banner, and wind_down writes no schedule entry either:
    # the only mechanism that would resume it keys off a condition its own
    # directive guarantees will never occur. That is the bug, and it is a
    # one-way door -- the window stops and nothing on this machine is going to
    # start it again.
    #
    # Everything needed is already in the `wound` ledger: the session, the
    # band, and the quantized epoch of the budget window the directive named
    # ("the budget resets at HH:MM"). So: a session wound down at BAND 2,
    # IDLE now (not working, not at a prompt -- `waiting` is decided below and
    # is not idle by the time it matters, and a window at a prompt is asking,
    # not stopped), whose epoch HAS PASSED, WITH AN OPEN HANDOVER, gets the
    # same message the due path sends, once, under the same PROMPTED dedup.
    #
    # WHAT IT MUST NOT POKE, and each is a real window somebody would be
    # angry about:
    #   * a lane that FINISHED -- its handover is in done/ (wound_lane_open);
    #   * a window the user opted out of restarts (--optout), or one whose
    #     account has the watchdog switched off -- exactly the due path's
    #     gates, in the same order, so there is one answer to "will anything
    #     type into this window" and not two;
    #   * a window the user opted out of MONITORING since. The wind-down that
    #     stopped it was the monitor's doing; taking the window out of the
    #     monitor's hands afterwards reads as "leave this one alone", and the
    #     cheap reading of an ambiguous signal is the one that types nothing;
    #   * a session with no pane (a background job): there is nothing to type
    #     into, which is why the due path needs a paneid too;
    #   * A PANE THAT IS ASKING A QUESTION. `waiting` is decided below, and it
    #     needs the same prompt on two consecutive passes -- too slow to guard
    #     this, which would have typed the continue message into a y/n dialog
    #     on the first pass and answered it with Enter. So this asks
    #     prompt_scan directly: one pass, and an idle pane with a numbered
    #     option on it is a question, not a window that stopped.
    #
    # It is VISIBLE before it fires: the state becomes `resume-due`, which the
    # dashboard's STATE column draws and --dry-run and --status print, with
    # WOULD-RESUME in the action column. A resume nobody can see coming is the
    # bug one level up from this one.
    if [ -z "$acted" ] && [ "$state" = idle ] && [ -n "$paneid" ] \
       && [ "$WOUND_RESUME" = on ]; then
      hkey="$(last_hard_wound "$sid")"
      case "$hkey" in ''|*[!0-9]*) hkey="" ;; esac
      # prompt_scan LAST: it is the only test here that reads the pane text,
      # and it costs nothing for a pane with no numbered option on it. It
      # resets its own globals on every call, so the `waiting` test below
      # calling it again is free of this one.
      if [ -n "$hkey" ] && [ "$now" -ge $(( hkey + GRACE )) ] \
         && ! prompted_near "$sid" "$hkey" \
         && wound_lane_open "$name" \
         && ! prompt_scan "$text" && [ "$menu" = 0 ]; then
        state=resume-due
        if [ "$optout" = 1 ]; then
          acted="opted-out"
        elif [ "$moptout" = 1 ]; then
          acted="monitor-opted-out"
        elif [ "$enabled" != 1 ]; then
          acted="watchdog-off"
        elif [ "$DRY" = 1 ]; then
          acted="WOULD-RESUME"
        elif [ "$BUDGET" = on ]; then
          budget_queue wound "$sid" "$paneid" "$hkey" "$name" "$ctx" "$cwd"
          acted="queued"
        else
          mux_tmux send-keys -t "$paneid" "$msg" 2>/dev/null
          sleep 1
          mux_tmux send-keys -t "$paneid" Enter 2>/dev/null
          printf '%s\t%s\t%s\n' "$sid" "$hkey" "$now" >> "$PROMPTED"
          acted="wound-resume"; resumed="$now"
          log "resumed ${sid:0:8} in $name (pane $paneid): wound down hard for the budget window that reset at $(date -d "@$hkey" '+%H:%M' 2>/dev/null || printf '%s' "$hkey"), idle since, handover still open"
          state="working"
        fi
      fi
    fi

    # STRANDED: NOTHING IS EVER GOING TO TOUCH THIS WINDOW.
    #
    # `idle` is a fact about the last turn; it is the same word for a lane that
    # finished ten minutes ago and for one that stopped mid-phase three days
    # ago with its handover half-written. MEASURED this week: four lanes sat at
    # `idle 3d` with open handovers, no schedule entry naming any of them, and
    # nothing anywhere said so -- the dashboard's most important sentence was
    # one it could not say.
    #
    # All five conditions, because each one removes a lane that IS accounted
    # for: an OPEN HANDOVER, which is what makes a window a lane rather than
    # one someone is sitting in (it used to be the ➥ in the name, which a
    # rename could remove), idle (not working), idle for long enough, an
    # unfinished handover (there is
    # unfinished work; a done handover means the lane finished), and no pending
    # entry naming it -- its slug, its resume entry, or an `after:` waiting on
    # it -- because such an entry IS the thing that will touch it.
    #
    # IT IS A FACT SHOWN TO A HUMAN, NOT A TRIGGER. It deliberately cannot
    # reach the due/prompt path: it is only ever derived FROM idle, and the
    # restart above only ever acts on `due`. Automatic resume is a separate,
    # opt-in decision that is NOT being built -- an unrequested turn is a turn,
    # and this week showed what four of them cost.
    prev="$(awk -F'\t' -v s="$sid" '$1==s{v=$6} END{print v}' "$STATUS" 2>/dev/null)"

    prev_state="$(awk -F'\t' -v s="$sid" '$1==s{v=$6} END{print v}' "$STATUS" 2>/dev/null)"
    # WAITING: AN IDLE PANE THAT IS REALLY A QUESTION. The pane text is the
    # capture taken above, so this costs no tmux fork, and nothing at all for
    # a pane with no numbered option on screen. Seen on TWO consecutive passes
    # with the same prompt, so a dialog that flashes past is not news. Decided
    # before the stranded test: a lane at a prompt is not stranded, it is
    # asking. Like stranded, a fact shown to a human and never a trigger.
    if [ "$menu" = 1 ] && [ "$state" = idle ]; then
      # `waiting` while it is young, `asking` from WATCHDOG_ASK_MIN; who is
      # told, and when, is ask_pass's.
      since="$(ask_since "$paneid" "$MENU_SHA")"; since="${since:-$now}"
      state=waiting
      [ "$ASK_MIN" -gt 0 ] && [ $(( now - since )) -ge $(( ASK_MIN * 60 )) ] && state=asking
      MENU_PANE[$paneid]=1
      ASK_ROWS+="$paneid"$'\t'"$sid"$'\t'"$MENU_SHA"$'\t'"$since"$'\t'"$name"$'\t'"$MENU_Q"$'\n'
      [ "$state" = "$prev_state" ] || log "$state: $name (pane $paneid) at a question menu: $MENU_Q"
    elif [ "$state" = idle ] && [ -n "$paneid" ] && prompt_scan "$text"; then
      pprev="${NOTIFY_PROMPT_PREV[$paneid]-}"; since="$now"
      if [ -n "$pprev" ] && [ "${pprev%%$'\t'*}" = "$PROMPT_SHA" ]; then
        since="${pprev#*$'\t'}"; state=waiting
      fi
      NOTIFY_PROMPT_ROWS+="$paneid"$'\t'"$PROMPT_SHA"$'\t'"$since"$'\n'
      if [ "$state" = waiting ]; then
        [ "$prev" = waiting ] || log "waiting: $name (pane $paneid) at a prompt: $PROMPT_Q"
        notify_waiting "$paneid" "$name" "$since"
      fi
    elif [ "$prev" = waiting ]; then
      log "no longer waiting: $name is now $state"
    fi
    # A RESUME THE BUDGET QUEUED reads `queued` until its wave serves it.
    [ "$acted" = queued ] && state=queued

    # THE REST OF IDLE, part one: the three that must be decided BEFORE the
    # stranded test, because each is a window that IS going somewhere.
    #   error       the turn ended on an API error; nothing will retry it
    #   paused      a hard wind-down stopped it, and the budget window it was
    #               told about has not come back yet (resume-due once it has)
    #   background  the turn ended but a tool shell it started still runs --
    #               a test run, a CI watch, a poller. MEASURED: 38-int-a read
    #               idle (and would have gone stranded after two hours) while
    #               its tests ran in the background.
    if [ "$state" = idle ]; then
      hkey="$(last_hard_wound "$sid")"
      if [[ "$said" == "API Error"* ]]; then
        state=error
      elif [ -n "$hkey" ] && [ "$hkey" -gt "$now" ] 2>/dev/null; then
        state=paused; limkind=session
      elif [ "$W_BG" = 1 ]; then
        state=background
      fi
    fi

    stranded=""; lane=""
    if [ "$state" = idle ] && [ "${STRANDED_MIN:-0}" -gt 0 ] 2>/dev/null \
       && [ "$idle" -ge $(( ${STRANDED_MIN:-0} * 60 )) ] 2>/dev/null; then
      lane="$(lane_slug_of "$name")"
      if [ -n "$lane" ] && [ -f "$HANDOVERS/STATUS-$lane.md" ] \
         && [ ! -f "$HANDOVERS/done/STATUS-$lane.md" ] \
         && ! sched_names_slug "$lane" && ! sched_under_slug "$lane"; then
        stranded=1
      fi
    fi
    if [ -n "$stranded" ]; then
      state=stranded
      [ "$prev" = stranded ] || \
        log "stranded: $name idle $(dur_hm "$idle") with an open handover ($HANDOVERS/STATUS-$lane.md) and no pending schedule entry naming it"
      notify_alert "stranded:$lane" stranded "${MUXTOPUS_NOTIFY_STRANDED:-on}" "stranded: $name" \
        "idle $(dur_hm "$idle") with an open handover ($HANDOVERS/STATUS-$lane.md) and no pending schedule entry naming it"
    elif [ "$prev" = stranded ]; then
      log "no longer stranded: $name is now $state"
    fi

    # STALLED: what stranded says at two hours, said at WATCHDOG_STALL_MIN.
    # Every condition stranded has -- an open handover, idle long enough, no
    # pending entry naming it or opening under it -- plus the two that tell a
    # lane waiting ON PURPOSE from one that has been forgotten:
    #   * nothing running. A live tool shell made it `background` above; the
    #     footer's "N shell(s)" is asked as well, because it is Claude Code's
    #     own count and covers a shell this pass's process walk did not see
    #     (pane_footer_busy);
    #   * a pane, at its own prompt: `waiting` (a question) was decided above.
    # Like stranded it is a FACT, and on its own it types nothing: what the
    # orchestrator is told, and the opt-in nudge, are report_pass's.
    if [ "$state" = idle ] && [ -n "$paneid" ] && [ "${STALL_MIN:-0}" -gt 0 ] 2>/dev/null \
       && [ "$idle" -ge $(( ${STALL_MIN:-0} * 60 )) ] 2>/dev/null; then
      lane="$(lane_slug_of "$name")"
      if [ -n "$lane" ] && [ "$lane" != - ] && [ -f "$HANDOVERS/STATUS-$lane.md" ] \
         && [ ! -f "$HANDOVERS/done/STATUS-$lane.md" ] \
         && ! sched_names_slug "$lane" && ! sched_under_slug "$lane" \
         && ! pane_footer_busy "$text"; then
        state=stalled
      fi
    fi
    if [ "$state" = stalled ] && [ "$prev" != stalled ] && [ "$prev" != asking ]; then
      log "stalled: $name idle $(dur_hm "$idle") at its prompt with an open handover ($HANDOVERS/STATUS-$lane.md) and nothing running"
    fi

    # THE REST OF IDLE, part two: what is left once stranded has had its say.
    # A window whose lane has an OPEN handover and that is idle is HANDED OFF
    # -- it stopped at a checkpoint and left a note for whoever comes next;
    # stranded is the same window two hours on with nothing pending for it.
    # ORCHESTRATING is a handed-off window whose lanes are still pending
    # under it: idle on purpose. DONE is a lane whose handover is in done/ --
    # `handover.sh done` was run, the window is safe to close.
    if [ "$state" = idle ]; then
      lane="$(lane_slug_of "$name")"
      if [ -n "$lane" ] && [ "$lane" != - ]; then
        if [ -f "$HANDOVERS/STATUS-$lane.md" ] && [ ! -f "$HANDOVERS/done/STATUS-$lane.md" ]; then
          if sched_under_slug "$lane"; then state=orchestrating; else state=handed-off; fi
        elif [ -f "$HANDOVERS/done/STATUS-$lane.md" ]; then
          state=done
        fi
      fi
    fi
    # Said here, after the idle states are all decided, so the line names the
    # one it became (handed off, done) rather than the `idle` on the way.
    if [ "$prev" = stalled ] && [ "$state" != stalled ] && [ "$state" != stranded ]; then
      log "no longer stalled: $name is now $state"
    fi

    # THE TAGS, comma separated, `-` for none: the process tree's (above),
    # then the facts that are not processes. The dev servers are added after
    # the loop (tag_servers), because which window owns one depends on all of
    # them.
    tags="$W_TAGS"
    case "$state" in
      limited|due|queued|resume-due|paused) [ -n "$limkind" ] && tags+="${tags:+,}$limkind" ;;
    esac
    lane="$(lane_slug_of "$name")"
    if [ -n "$lane" ] && [ "$lane" != - ]; then
      if [ -f "$HANDOVERS/QUESTIONS-$lane.md" ] \
         && ! grep -qE '^[^A-Za-z0-9_]*ANSWERED([^A-Za-z0-9_]|$)' "$HANDOVERS/QUESTIONS-$lane.md" 2>/dev/null; then
        tags+="${tags:+,}asking"
      fi
      case "${TAG_PRIO[$lane]-p1}" in p1) ;; *) tags+="${tags:+,}${TAG_PRIO[$lane]}" ;; esac
    fi
    [[ "$text" == *"Compacting conversation"* ]] && tags+="${tags:+,}compacting"
    # Spent at its context cap and asking for a fresh run (relaunch_judge).
    if [ -n "$lane" ] && [ "$lane" != - ] && [ -n "$paneid" ] && [ "$optout" != 1 ] \
       && relaunch_judge "$lane" "$state" "$idle" "$ctx" "$tags" "$text"; then
      if [ "$RL_VERDICT" = go ]; then
        RELAUNCH_ROWS+="$lane"$'\t'"$paneid"$'\t'"$RL_N"$'\t'"$RL_SRC"$'\t'"$RL_OUT"$'\t'"${cwd:--}"$'\t'"$name"$'\t'"${RL_LINE//$'\t'/ }"$'\n'
      else
        # No more relaunches: it is a question for a person now (ask_pass).
        state=asking; MENU_PANE[$paneid]=1
        since="$(ask_since "$paneid" relaunch-max)"; since="${since:-$now}"
        ASK_ROWS+="$paneid"$'\t'"$sid"$'\t'relaunch-max$'\t'"$since"$'\t'"$name"$'\t'"relaunched $RELAUNCH_MAX times and stopped at its context cap again: relaunch it by hand or re-plan"$'\n'
        [ "$prev_state" = asking ] || log "asking: $name has been relaunched $RELAUNCH_MAX times and asks for r$RL_N"
      fi
    fi
    # A run of its own stopped before it finished, not yet requeued (lost_pass).
    [ -n "$lane" ] && [ "$lane" != - ] && compgen -G "$DONE_DIR/$lane/*.lost" >/dev/null && tags+="${tags:+,}lost"

    # PID IS THE LAST COLUMN, and it is there for the dashboard rather than for
    # this daemon. A closed window's row is correct here only until the next
    # pass, so a session that ended a second after one lingered on screen for
    # most of the interval. Publishing the pid lets a reader check liveness
    # itself, against a /proc walk it is doing anyway, and drop the row on its
    # own frame. Appended, so an older reader keeps parsing the row it knows.
    #
    # SAID COMES AFTER IT, index 19, for the same reason: the dashboard's
    # reader is positional with a length guard on every field past the sixth
    # and muxstats.py reads only columns 0 and 2, so an old dashboard on a new
    # file, or a new one on an old file, loses nothing. Being the last column
    # is also why last_turn folds every tab and newline out of it.
    #
    # TAGS COMES AFTER SAID, index 20, by the same rule: appended, so every
    # reader that knew twenty columns keeps reading them. It can hold no tab:
    # every tag is built here from fixed words, a slug and a port.
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$sid" "$name" "$paneid" "$ver" "$ctx" "$state" "$reset" "$acted" \
      "$resumed" "$spent" "$rd" "$optout" "$model" "$idle" "$jobid" \
      "${cwd:--}" "${wound:--}" "$moptout" "$pid" "${said:--}" "${tags:--}" >> "$tmp"
  done

  tag_servers "$tmp"
  mv "$tmp" "$STATUS"
  # Before the schedules, so the entry it writes launches in this pass.
  relaunch_pass "$enabled"
  # The other hosts' lanes, before anything below judges or reports them.
  hosts_pass
  units_pass
  # The resumes the scan queued, served as a wave -- before the launches, so
  # a fresh resume's entry is launched in this same pass when the gate allows.
  budget_resume_wave "$msg"
  nudge_point
  sweep_repos
  tree_adopt
  tree_reparent
  snapshot_windows "$now"
  # Nothing judged, nothing held: a disarmed daemon (check_schedules returns
  # at its first line) must not alert on a reading from before it was.
  MEM_STATE=""; MEM_HELD=0
  check_schedules
  NOTIFY_FAM[waiting]=1; NOTIFY_FAM[stranded]=1
  tag_alerts
  disk_alert
  # The guard's own alert: once when it trips, "cleared" once it recovers.
  NOTIFY_FAM[memory]=1
  if [ "$NOTIFY_READY" = 1 ] && [ "$MEM_STATE" = low ]; then
    notify_alert "memory:low" memory "${MUXTOPUS_NOTIFY_TROUBLE:-on}" \
      "memory low: new windows held" "$MEM_REASON"
  fi
  if [ "$NOTIFY_READY" = 1 ]; then
    notify_schedules
    notify_done
    notify_questions
    notify_auth
    notify_limits
  fi
  notify_sessions
  # After every state and every verdict this pass publishes, and before
  # notify_end, which writes the phone's ledger the fallback adds to.
  # The lost runs first: the lane is told before its parent hears of it, and
  # the report can say what stopped it.
  lost_pass "$now" "$enabled"
  report_pass "$now" "$enabled"
  ask_pass "$now" "$enabled"
  done_pass "$now" "$enabled"
  check_update "$now"
  notify_end
  heartbeat "$(grep -c '' "$STATUS" 2>/dev/null)"
  # Keep the limit figures warm on their own hourly clock. --ensure is a no-op
  # when the cache is young, so this costs nothing between the hours, and it is
  # also what catches a limit resetting EARLY: nobody is watching the dashboard
  # at 4am, and the good surprise is worth a notification.
  # NOT FOR AN ACCOUNT THAT HAS NOT LOGGED IN. The probe starts a real claude
  # process; with no credentials it sits on the login screen until the timeout
  # kills it, so an unattended second profile would spawn a doomed ~450 MB
  # session every hour forever. The credentials file is the marker because it is
  # what a login writes -- after-update.sh checks the same one.
  # NAMED, not inherited. The environment happens to be right here, but the
  # account these figures belong to is not a thing to leave to chance: the
  # numbers decide when a limited window is restarted.
  # WHILE ANYTHING WORKS, THE BUDGET GUARD READS MORE OFTEN: its estimate
  # runs from the last reading, and an hour-old one is an hour of guessing.
  # A probe costs no tokens (a throwaway claude, ~15 s); an idle account keeps
  # the hourly clock.
  local every="$USAGE_EVERY"
  if [ "$BUDGET" = on ] && [ "${BG_WORKING:-0}" -gt 0 ] && [ "${BG_PROBE:-0}" -gt 0 ] \
     && [ "$BG_PROBE" -lt "$every" ] 2>/dev/null; then
    every="$BG_PROBE"
  fi
  if [ -x "$SCRIPT_DIR/claude-usage.sh" ] && [ -f "$MUX_CONFIG_DIR/.credentials.json" ]; then
    if [ -n "$MUX_PROFILE" ]; then
      "$SCRIPT_DIR/claude-usage.sh" --profile "$MUX_PROFILE" --ensure "$every" >/dev/null 2>&1
    else
      "$SCRIPT_DIR/claude-usage.sh" --ensure "$every" >/dev/null 2>&1
    fi
  fi
  # LAST, and on its own five-minute clock. Everything above this line is the
  # daemon's job; this is the ledger the insights view (dashboard `i`) and
  # `muxtopus stats` read, accruing whether or not anybody is looking.
  stats_collect "$now"
  if [ "$DRY" = 1 ]; then
    { printf '%s\n' "$STATUS_COLS"
      awk -F'\t' 'BEGIN{OFS="\t"} {$1=substr($1,1,8);
        if ($9!="-" && $9!="") $9=strftime("%m-%d %H:%M",$9); print}' "$STATUS"
    } | column -t -s $'\t'
  fi
  return 0
}

if [ "$MODE" = tree ]; then
  tree_adopt
  tree_reparent
  { printf 'WINDOW\tID\tSTATE\tOPENED\n'; tree_print; } | column -t -s $'\t'
  exit 0
fi

if [ "$MODE" = budget ]; then
  budget_check
  hm() { [ -n "$1" ] && date -d "@$1" '+%a %H:%M' 2>/dev/null || printf -- '-'; }
  echo "# account=$MUX_LABEL budget=$BUDGET plan=$BG_PLAN ($BG_PLAN_SRC)"
  printf '%-16s %s\n' knobs "cap ${BG_LANES} windows · hold at ${BG_HOLD}% · wind down at ${HARD_PCT}% · ${BG_LANE_PCT}%/lane-hour · start ${BG_START}% · checkpoint ${BG_CKPT}m · ${BG_DAY}%/day · waves of ${BG_WAVE} per ${BG_WAVE_MIN}m · fresh above ${BG_FRESH_CTX} tokens"
  printf '%-16s %s\n' classes "release +10 · p1 0 · ops -5 · p2 -10 (on the hold and the wind-down lines)"
  if [ -n "$BG_EST" ]; then
    printf '%-16s ~%s%% (%s); resets %s\n' session "$BG_EST" "$BG_EST_SRC" "$(hm "$BG_RESET_AT")"
    if [ -n "$BG_EXHAUST_AT" ]; then
      printf '%-16s runs out ~%s at %s%%/h (%s)\n' projected "$(hm "$BG_EXHAUST_AT")" "$BG_RATE" "$BG_RATE_SRC"
    else
      printf '%-16s lasts to the reset at %s%%/h (%s)\n' projected "$BG_RATE" "$BG_RATE_SRC"
    fi
  elif [ "${BG_NO_SESSION:-0}" = 1 ]; then
    printf '%-16s no 5-hour limit on this account -- only the cap, the waves and the week hold\n' session
  else
    printf '%-16s blind: %s -- only the cap and the waves hold\n' session "$BG_BLIND"
  fi
  if [ -n "$BG_WEEK_EFF" ]; then
    printf '%-16s %s%% effective (%s%% read + %s manual reset(s)); pace allows %s%% now; resets %s\n' \
      week "$BG_WEEK_EFF" "$BG_WEEK" "$BG_RESETS_USED" "$BG_WEEK_ALLOWED" "$(hm "$BG_WEEK_RESET_AT")"
  else
    printf '%-16s unknown (no week reading)\n' week
  fi
  printf '%-16s %s working, %s started since the last scan, %s in waves the last %sm\n' windows "$BG_WORKING" "$(( BG_RUNNING - BG_WORKING ))" "$BG_WAVED" "$BG_WAVE_MIN"
  for _p in release p1 ops p2; do
    if budget_gate "$_p" 0; then printf '%-16s a %s launch would START now\n' "gate $_p" "$_p"
    else printf '%-16s %s\n' "gate $_p" "$BG_HOLD_WHY"; fi
  done
  exit 0
fi

if [ "$MODE" = health ]; then
  report_health
  exit $?
fi

if [ "$MODE" = check ]; then
  sched_check "${CHECK_ARG:-}" "${CHECK_BODY:-}"
  exit $?
fi

if [ "$MODE" = migrate ]; then
  if [ "${MIGRATE_DRY:-}" = dry ]; then
    migrate_window_names dry
  else
    migrate_window_names && : > "$NAMES_MIGRATED"
  fi
  exit 0
fi

if [ "$MODE" = sync-inputs ]; then
  [ -n "$SYNC_ARG" ] || { echo "usage: claude-watchdog.sh --sync-inputs <schedule entry>" >&2; exit 2; }
  [ -f "$SYNC_ARG" ] || SYNC_ARG="$SCHEDULES/${SYNC_ARG%.md}.md"
  inputs_sync "$SYNC_ARG"; exit $?
fi

if [ "$MODE" = restore ]; then
  restore_windows "${RESTORE_FILE:-$SNAPSHOT_LAST}"
  exit $?
fi

if [ "$MODE" = daemon ]; then
  log "watchdog started for $MUX_LABEL (interval ${INTERVAL}s, soft $SOFT_PCT%, hard $HARD_PCT%)"

  # ARMED ON FIRST START, because a watchdog that watches without acting is
  # not what anyone installs one for -- and because check_schedules is gated
  # on $ENABLED, a disarmed daemon silently drops every window `c` asks for.
  #
  # THE BUG THIS FIXES. `: > "$ENABLED"` lived only in --install, which is the
  # SYSTEMD path. On a machine with no systemd --user (a container, WSL, macOS,
  # a bare login) muxtopus starts the daemon with nohup instead, and that path
  # never armed it. Measured on a fresh Ubuntu box: the daemon had been up for
  # 39 minutes, a schedule entry written by `c` had sat `pending` for 19 of
  # them, the dashboard showed two windows, and the log said "0 pending
  # schedule(s)" -- because check_schedules returned at its first line.
  #
  # ONCE, AND NEVER AGAIN. ARMED_ONCE records that the decision has been made,
  # so disarming with `w` or --off sticks. A machine that was deliberately
  # disarmed BEFORE this existed has no record either way and is armed once
  # here; the log line below says so, and one `w` settles it for good.
  if [ ! -f "$ARMED_ONCE" ]; then
    : > "$ARMED_ONCE"
    if [ -f "$ENABLED" ]; then
      log "arm/disarm recorded as already decided (armed)"
    else
      : > "$ENABLED"
      log "armed: this install had no record of an arm/disarm decision" \
          "-- press w on the dashboard to disarm"
    fi
  fi

  # ONCE: take the ➥ markers off windows an older release opened, so a session
  # is not half one convention and half the other for as long as those windows
  # live. Guarded by its own file rather than by ARMED_ONCE -- an install that
  # has been armed for months still needs this exactly once.
  if [ ! -f "$NAMES_MIGRATED" ]; then
    migrate_window_names && : > "$NAMES_MIGRATED"
  fi
  # RELOAD BY RE-EXEC. A running daemon is a bash loop holding the values it
  # parsed at start, so a config edit -- or SIGHUP, from --reload or from
  # `systemctl --user reload` -- replaces the process with a fresh read of
  # everything: both config layers and this script itself. A pass in flight
  # completes first, because bash runs a trap between commands, never inside
  # one. The sleep is reaped before the exec so it cannot linger as a zombie
  # under the new process, which would not know it as a child.
  _SLEEP=""
  reload() {
    log "reloading: $1"
    [ -n "$_SLEEP" ] && { kill "$_SLEEP" 2>/dev/null; wait "$_SLEEP" 2>/dev/null; }
    exec "$SELF" "${_ARGV[@]}"
  }
  trap 'reload SIGHUP' HUP
  # A NEW RELEASE INSTALLED UNDER IT is reloaded onto, however it got there:
  # `muxtopus update --apply` (which also sends SIGHUP, so this finds nothing
  # left to do), get.sh, install.sh, or a `git pull` in a checkout. Before
  # this, a release installed by hand ran beside a daemon still executing the
  # old one until somebody remembered --reload. The check is VERSION beside
  # this script, read once per pass by a builtin. A change is acted on at the
  # end of the NEXT pass, not this one: an install is many files written one
  # after another, and a pass's worth of quiet is what says it has finished.
  # And only onto a script that parses -- a half-written one is waited out,
  # never exec'd into a dead daemon.
  RUN_VERSION=""; read -r RUN_VERSION < "$WD_SRC/VERSION" 2>/dev/null || true
  _VSEEN=""; _VBAD=""
  version_point() {
    local v=""
    read -r v < "$WD_SRC/VERSION" 2>/dev/null || return 0
    [ -n "$v" ] && [ -n "$RUN_VERSION" ] && [ "$v" != "$RUN_VERSION" ] || return 0
    if [ "$v" != "$_VSEEN" ]; then
      _VSEEN="$v"; _VBAD=""
      log "muxtopus $v is installed (this daemon runs $RUN_VERSION): reloading onto it after the next pass"
      return 0
    fi
    if ! bash -n "$SELF" 2>/dev/null; then
      [ -n "$_VBAD" ] || log "muxtopus $v is installed, but $SELF does not parse yet -- staying on $RUN_VERSION until it does"
      _VBAD=1; return 0
    fi
    reload "muxtopus $RUN_VERSION -> $v installed"
  }
  # GO NOW (--nudge). The dashboard signals the moment it writes a schedule
  # entry, so `c` opens a window in about a second instead of waiting out the
  # poll. The trap only records it and cuts a sleep short; what ANSWERS it is
  # nudge_point, at the next safe place -- the top of the next session the
  # pass scans, the end of the scan, or the loop below -- which runs
  # check_schedules on its own rather than a whole pass first (see
  # nudge_point for what that used to cost).
  #
  # SIGCONT because its default action is to do nothing to a running process
  # (see --nudge above): a daemon from an older release ignores the nudge
  # instead of being killed by it.
  _NUDGED=""
  nudge() { _NUDGED=1; [ -n "$_SLEEP" ] && kill "$_SLEEP" 2>/dev/null; return 0; }
  trap 'nudge' CONT
  # AFTER THE TRAP, NEVER BEFORE. The pid file is what tells --nudge that this
  # daemon will CATCH the signal rather than merely survive it, so publishing
  # it while the trap was still un-installed would re-open a narrow version of
  # the very race this file exists to close.
  printf '%s\n' "$$" > "$STATE_DIR/daemon.pid" 2>/dev/null || true
  CONF_SEEN="$STATE_DIR/config.seen"; : > "$CONF_SEEN"
  while :; do
    # NOT cleared here any more: a nudge that woke the sleep is answered by
    # the pass's first nudge_point, before it scans anything.
    pass
    # An edit to either file takes effect within one interval, without anyone
    # remembering to restart anything. -nt is a builtin: no fork when quiet.
    if [ "$MUX_CONFIG" -nt "$CONF_SEEN" ] || \
       { [ -n "${MUX_PROFILE_CONF:-}" ] && [ "$MUX_PROFILE_CONF" -nt "$CONF_SEEN" ]; }; then
      reload "config changed"
    fi
    version_point
    # A nudge that landed after the pass's last nudge_point -- during its own
    # check_schedules, the notifications or the hourly usage probe. Answered
    # here, and the sleep still follows: the pass itself has just run.
    nudge_point
    # Sleep in the background and wait on it: a trap cannot interrupt a
    # foreground command, but it does return from `wait` at once.
    sleep "$INTERVAL" & _SLEEP=$!; wait "$_SLEEP"; _SLEEP=""
    # Woken by a nudge: the schedules first, then the pass this wake was
    # going to be anyway. With no session files the pass would reach its
    # first nudge_point only after the scan; this one makes the order the
    # same on an empty machine as on a busy one.
    nudge_point
  done
else
  pass
fi
