#!/usr/bin/env bash
# MUXTOPUS_SCHED_MIN_BRIEF: a work entry with a lost (too short) brief waits;
# off by default; it starts once the task is written; resume entries exempt.
#   bash tests/test_sched_min_brief.sh
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="$REPO/claude-watchdog.sh"
SC="$HOME/.code/schedules"; ST="$XDG_STATE_HOME/claude-watchdog"
mkdir -p "$ST"
entry() {  # entry NAME BODY
  printf 'type: work\nat: 2020-01-01 00:00\nslug: %s\ncwd: %s\nstatus: pending\n---\n%s\n' "$1" "$HOME" "$2" > "$SC/$1.md"
}
launched() { grep -q '^status: launched' "$SC/$1.md"; }
why() { awk -F'\t' -v b="$1.md" '$1==b{print $3}' "$ST/sched-why.tsv"; }
pass() { "$W" --once >/dev/null 2>&1; }
printf '● ready\n❯ \n' > "$HOME/fake-screen"
tmux new-session -d -s claude -n home -x 160 -y 40 "sleep 600"
"$W" --on >/dev/null

echo "== off by default: a short brief starts"
entry shortoff "carry on"; pass
check "MUXTOPUS_SCHED_MIN_BRIEF unset: launches" launched shortoff

echo "== on: a short brief waits, with the reason"
export MUXTOPUS_SCHED_MIN_BRIEF=40
entry shorton "carry on"; pass
check "8 characters under 40: not launched" bash -c "! grep -q '^status: launched' '$SC/shorton.md'"
check "..and --check says why" grep -q "under MUXTOPUS_SCHED_MIN_BRIEF=40" <<<"$(why shorton)"

echo "== the task is written: it starts"
entry shorton "You are lane shorton. Do the whole task that is written right here."; pass
check "long enough now: launches" launched shorton
unset MUXTOPUS_SCHED_MIN_BRIEF
sb_cleanup 2>/dev/null
echo "PASS=$PASSES FAIL=$FAILS"; [ "$FAILS" = 0 ]
