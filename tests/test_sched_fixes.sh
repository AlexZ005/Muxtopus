#!/usr/bin/env bash
# THREE SCHEDULER FIXES seen on 4 Dec, one section each:
#   1. a stale usage reading is BLIND and never holds by itself (a probe that
#      failed for days kept week=100% in force); a host on the controller's
#      account takes the controller's reading when its own is older.
#   2. `after:` follows the lane the schedule LAUNCHED, never an unrelated
#      window that only has the same name; --check warns when a pending
#      entry's slug is an open window's name.
#   3. a lane handed to another host is not "exited" (its row is host:-), and
#      the hand-off keeps `after:`, so the launching host re-checks the chain.
#   bash tests/test_sched_fixes.sh
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="$REPO/claude-watchdog.sh"
SC="$HOME/.code/schedules"; ST="$XDG_STATE_HOME/claude-watchdog"; HO="$HOME/.code/handovers"
mkdir -p "$ST"
NOW="$(date +%s)"
usage() {  # usage FILE AGE_MIN WEEK_PCT
  local wr=$(( NOW + 144 * 3600 )) sr=$(( NOW + 240 * 60 ))
  printf 'at\t%s\nsession_pct\t5\nsession_reset\t%s\nsession_reset_at\t%s\nweek_pct\t%s\nweek_reset\t%s\nmodel\tFable\nmodel_pct\t0\naccount\tpersonal\n' \
    $(( NOW - $2 * 60 )) "$(date -d "@$sr" +%H:%M)" "$sr" "$3" "$(date -d "@$wr" '+%b %d, %H:%M')" > "$1"
}
entry() {  # entry NAME [after]
  printf 'type: work\nat: 2020-01-01 00:00\nslug: %s\ncwd: %s\n%sstatus: pending\n---\ncarry on\n' \
    "$1" "$HOME" "${2:+after: $2
}" > "$SC/$1.md"
}
launched() { grep -q '^status: launched' "$SC/$1.md"; }
why() { awk -F'\t' -v b="$1.md" '$1==b{print $3}' "$ST/sched-why.tsv"; }
pass() { "$W" --once >/dev/null 2>&1; }
printf '● ready\n❯ \n' > "$HOME/fake-screen"
tmux new-session -d -s claude -n home -x 160 -y 40 "sleep 600"
"$W" --on >/dev/null

echo "== 1. a stale reading never holds"
usage "$ST/usage.tsv" 1 100; entry wk; pass
check "fresh week=100%: held" bash -c "! grep -q '^status: launched' '$SC/wk.md'"
check "..and it says the week" grep -q "week is at its limit" <<<"$(why wk)"
usage "$ST/usage.tsv" 8640 100; pass
check "the same reading 6 days old: blind, launches" launched wk
rm -f "$SC"/*.md; tmux kill-window -t claude:wk 2>/dev/null
echo "== 1b. the controller's pushed reading replaces a stale own one"
usage "$ST/usage.tsv" 8640 100; usage "$ST/usage-controller.tsv" 1 10
entry pushed; pass
check "own stale, pushed fresh (10%): launches" launched pushed
rm -f "$SC"/*.md
usage "$ST/usage.tsv" 1 100; usage "$ST/usage-controller.tsv" 3 10; entry own; pass
check "own fresher than the pushed one: the own reading holds" bash -c "! grep -q '^status: launched' '$SC/own.md'"
rm -f "$SC"/*.md "$ST/usage-controller.tsv"; usage "$ST/usage.tsv" 1 10

echo "== 2. after: follows the launched lane, not a window of that name"
tmux new-window -d -t claude: -n olddep "claude"
sleep 1
entry chainb olddep; pass
check "an unrelated window named olddep does not count as the lane" bash -c "! grep -q '^status: launched' '$SC/chainb.md'"
check "..and the reason says nothing launched it" grep -q "nothing launched it" <<<"$(why chainb)"
entry olddep; out="$("$W" --check "$SC/olddep.md" 2>/dev/null)"
check "--check warns when a pending slug is an open window's name" grep -q "WARNING .*window is already named \"olddep\"" <<<"$out"
printf 'x\n' > "$HO/done/STATUS-olddep.md"; pass
check "a done handover releases the chain" launched chainb
rm -f "$SC"/*.md "$HO/done"/*; tmux kill-window -t claude:olddep 2>/dev/null; tmux kill-window -t claude:chainb 2>/dev/null

echo "== 3. a lane on another host is not an exited window"
printf 'farlane\t\tpc:-\tpc:-\t%s\tfarlane.md\n' "$NOW" > "$ST/tree.tsv"
entry nextlane farlane; pass
check "handed to a host, no done handover: holds" bash -c "! grep -q '^status: launched' '$SC/nextlane.md'"
check "..saying where it runs" grep -q "runs on pc" <<<"$(why nextlane)"
printf 'x\n' > "$HO/done/STATUS-farlane.md"; pass
check "its handover done: released" launched nextlane
check "the hand-off copy keeps after:" grep -qF '/^(host|status|at|launched|slug|lane-env): /' "$REPO/claude-watchdog.sh"
sb_cleanup 2>/dev/null
echo "PASS=$PASSES FAIL=$FAILS"; [ "$FAILS" = 0 ]
