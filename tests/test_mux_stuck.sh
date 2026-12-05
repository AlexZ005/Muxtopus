#!/usr/bin/env bash
# mux-stuck: the table of what is not moving, from published files.
#
#   bash tests/test_mux_stuck.sh
#
# No daemon and no tmux server of any use: the watchdog's files are written by
# hand, which is the whole of what mux-stuck reads.
SB_SOCKET="mxstuck$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
ST="$XDG_STATE_HOME/claude-watchdog"; SC="$HOME/.code/schedules"; HO="$HOME/.code/handovers"
mkdir -p "$ST/hosts/pc"
S="$REPO/mux-stuck"
row() {  # row NAME PANE STATE IDLE [TAGS]
  printf 'sid-%s\t%s\t%s\t0\t0\t%s\t-\t\t\t0\t0\t0\t-\t%s\t\t/x\t-\t0\t1\t-\t%s\n' "$1" "$1" "$2" "$3" "$4" "${5:--}"
}

out="$("$S" 2>&1)"; rc=$?
check "nothing published: exit 2, said so" bash -c "[ $rc = 2 ] && grep -q 'published nothing' <<<'$out'"

: > "$ST/status.tsv"; row fine %1 working 5 >> "$ST/status.tsv"
printf '%s\t1\t0\t30\n' "$(date +%s)" > "$ST/heartbeat"
out="$("$S" 2>&1)"; rc=$?
check "all moving: exit 0" [ "$rc" = 0 ]
check "..and says so" [ "$out" = "nothing is stuck" ]

for e in gate full; do printf 'type: work\nslug: lane-%s\nstatus: pending\n---\nx\n' "$e" > "$SC/$e.md"; done
printf 'type: work\nslug: gone\nstatus: launched\n---\nx\n' > "$SC/gone.md"
{ printf 'gate.md\tblocked\tblocked: waiting for other\t1\n'
  printf 'full.md\theld\theld: pc runs 4 of its 4 lanes\t1\n'
  printf 'gone.md\theld\theld: old news\t1\n'
  printf 'later.md\twaiting\twaiting: not yet\t1\n'; } > "$ST/sched-why.tsv"
{ row menu %2 asking 1200; row stuck %3 stalled 1800 asking; row capped %4 handed-off 900
  row quiet %5 handed-off 900; row done1 %6 done 900; row lim %7 limited 60; } >> "$ST/status.tsv"
printf '%%2\tsid\tsha\t1\t-\t-\tmenu\tWhich store?\n' > "$ST/asking.tsv"
printf '# capped\nCHECKPOINT for relaunch\n' > "$HO/STATUS-capped.md"
row far %9 stranded 9000 > "$ST/hosts/pc/status.tsv"

out="$("$S" 2>&1)"; rc=$?
has() { grep -qE "$1" <<<"$out"; }
check "something stuck: exit 1" [ "$rc" = 1 ]
check "a header" has '^KIND +LANE +WHERE +REASON$'
check "blocked, with the scheduler's sentence" has '^blocked +lane-gate +gate\.md +blocked: waiting for other$'
check "held" has '^held +lane-full +full\.md +held: pc runs'
check "an entry launched since is not listed" bash -c "! grep -q 'old news' <<<\"\$1\"" _ "$out"
check "a waiting entry is not stuck" bash -c "! grep -q 'not yet' <<<\"\$1\"" _ "$out"
check "asking, with the question" has '^asking +menu +%2 +Which store\?$'
check "stalled, with its unanswered questions" has '^stalled +stuck +%3 +idle 30m .*QUESTIONS file is unanswered$'
check "a checkpoint nobody relaunched" has '^checkpoint +capped +%4 +stopped at its context cap'
check "limited" has '^limited +lim +%7 '
check "another host's lane" has '^stranded +far +pc:%9 '
check "a handed-off or done window is not stuck" bash -c "! grep -qE ' (quiet|done1) ' <<<\"\$1\"" _ "$out"
check "--tsv: tab separated, no header" [ "$("$S" --tsv | head -1 | cut -f1,2)" = "$(printf 'blocked\tlane-gate')" ]

printf '%s\t1\t0\t30\n' $(( $(date +%s) - 4000 )) > "$ST/heartbeat"
check "a stopped watchdog is said" bash -c "'$S' 2>&1 >/dev/null | grep -q 'WARNING: the watchdog last scanned'"

printf '%s passed, %s failed\n' "$PASSES" "$FAILS"
sb_cleanup
[ "$FAILS" = 0 ]
