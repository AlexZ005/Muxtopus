#!/usr/bin/env bash
# THE RELAUNCH AT THE CONTEXT CAP: relaunch_judge and relaunch_pass.
#
#   bash tests/test_relaunch.sh
#
# WHY. MEASURED on 2026-12-05: a lane checkpointed with a `resume here (rN)`
# line and sat until somebody wrote the -rN schedule entry by hand.
#
# The windows are faked as in test_stall_reports.sh; the daemon is not. The
# written entry is due at once, so the test reads it with the budget guard
# holding nothing back and a fake `claude` to open.
SB_SOCKET="mxrelaunch$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="$REPO/claude-watchdog.sh"
ST="$XDG_STATE_HOME/claude-watchdog"; HO="$HOME/.code/handovers"; SC="$HOME/.code/schedules"
WK="$SB/work"; mkdir -p "$ST" "$WK" "$HOME/.claude/projects/p"
setkey() { sed -i "/^$1=/d" "$MUXTOPUS_CONFIG"; printf '%s=%s\n' "$1" "$2" >> "$MUXTOPUS_CONFIG"; }
setkey WATCHDOG_RELAUNCH 10

cat > "$SB/lane.sh" <<LANE
#!/bin/bash
printf '{"pid":%s,"sessionId":"sid-%s","cwd":"%s","version":"0","status":"idle","kind":"interactive","tmux":"x:@0.%s"}\\n' \\
  \$\$ "\$1" "\$2" "\$TMUX_PANE" > "\$HOME/.claude/sessions/\$\$.json"
printf '● ready\\n❯ \\n'
exec sleep 900
LANE
chmod +x "$SB/lane.sh"
old_turn() {
  printf '{"type":"assistant","timestamp":"%s","message":{"model":"x","content":[{"type":"text","text":"stopped"}],"usage":{"input_tokens":1}}}\n' \
    "$(date -u -d "-$2 minutes" +%FT%T.000Z)" > "$HOME/.claude/projects/p/sid-$1.jsonl"
}
# lane NAME [ENTRY]: a window, its tree row, and the entry it was opened from.
lane() {
  local d="$WK/$1" e="${2:-$1.md}"; mkdir -p "$d"
  tmux new-window -d -t claude: -n "$1" "$SB/lane.sh $1 $d"
  printf '%s\t\t%s\t%s\t%s\t%s\n' "$1" "$(tmux list-panes -t "claude:$1" -F '#{window_id}')" \
    "$(tmux list-panes -t "claude:$1" -F '#{pane_id}')" "$(date +%s)" "$e" >> "$ST/tree.tsv"
  old_turn "$1" 30
}
entry() {  # entry FILE SLUG [extra header line]
  { printf 'at: 2026-01-01 00:00\nstatus: launched\nslug: %s\ntype: work\ntitle: %s\nafter: somebody\n' "$2" "$2"
    printf 'cwd: %s\nmodel: opus\n' "$WK/$2"
    [ -n "${3:-}" ] && printf '%s\n' "$3"
    printf 'launched: 2026-01-01 00:00\n---\nThe original brief of %s.\n' "$2"; } > "$SC/$1"
}
checkpoint() { printf '# %s\nCHECKPOINT for relaunch\n%s\n' "$1" "$2" > "$HO/STATUS-$1.md"; }
has_window() { tmux list-windows -t claude -F '#{window_name}' | grep -qx "$1"; }
pass() { "$W" --once >/dev/null 2>&1; }
hdr() { sed -n '/^---$/q;p' "$SC/$1"; }

tmux new-session -d -s claude -n home -x 100 -y 40 "sleep 900"
# Disarmed while the stage is set; armed for the passes that act.
lane go; entry go.md go; checkpoint go '## resume here (r2: the fresh window reads this) phase 3 next'
lane off; entry off.md off 'relaunch: off'; checkpoint off '- resume here (r2): x'
lane plain; entry plain.md plain; checkpoint plain 'resume here: waiting for the e2e'
lane same same-r2.md; entry same-r2.md same; checkpoint same '- resume here (r2): x'
lane queued; entry queued.md queued; checkpoint queued '- resume here (r2): x'
printf 'at: 2030-01-01 00:00\nstatus: pending\nslug: queued\ntype: work\ncwd: %s\n---\nby hand\n' "$WK/queued" > "$SC/hand-made.md"
lane busy; entry busy.md busy; printf '# busy\n- resume here (r2): x\n' > "$HO/STATUS-busy.md"
lane spent; entry spent.md spent; checkpoint spent '- resume here (r10): x'
for i in $(seq 8); do printf 'spent\t%s\t%s\n' "$i" "$(date +%s)"; done > "$ST/relaunched.tsv"
sleep 2

echo "== --dry-run says it, and touches nothing"
"$W" --on >/dev/null
out="$("$W" --dry-run 2>&1)"
check "WOULD-RELAUNCH go" grep -q 'WOULD-RELAUNCH go as go-r2.md' <<<"$out"
check "..no entry written" [ ! -f "$SC/go-r2.md" ]
check "..window still there" has_window go

pass
echo "== the relaunch"
check "go-r2.md is written" [ -f "$SC/go-r2.md" ]
check "..for the same slug" grep -qx 'slug: go' <<<"$(hdr go-r2.md)"
check "..the header copied" grep -qx 'model: opus' <<<"$(hdr go-r2.md)"
check "..after: dropped" bash -c "! grep -q '^after:' '$SC/go-r2.md'"
check "..the body says where to continue" grep -q 'resume here (r2: the fresh window reads this) phase 3 next' "$SC/go-r2.md"
check "..and keeps the brief" grep -qx 'The original brief of go.' "$SC/go-r2.md"
check "the log says the old window was closed" grep -q 'relaunch go: wrote go-r2.md (from go.md) and closed go' "$ST/log"
check "..and the same pass took it up" grep -q 'schedule go-r2.md:' "$ST/log"

echo "== left alone"
check "relaunch: off" bash -c "[ ! -f '$SC/off-r2.md' ]"
check "..window kept" has_window off
check "a plain 'resume here:' line" has_window plain
check "a run that is already the one asked for" bash -c "[ ! -f '$SC/same-r3.md' ]"
check "..window kept" has_window same
check "a pending entry for the lane" bash -c "[ ! -f '$SC/queued-r2.md' ]"
check "no CHECKPOINT and a small context" bash -c "[ ! -f '$SC/busy-r2.md' ]"

echo "== the ninth time is a question, not a relaunch"
check "spent: no entry" [ ! -f "$SC/spent-r10.md" ]
check "..window kept" has_window spent
check "..state asking" [ "$(awk -F'\t' '$2=="spent"{print $6}' "$ST/status.tsv")" = asking ]
check "..in the ledger of questions" grep -q 'relaunched 8 times' "$ST/asking.tsv"

echo "== the next run copies the -rN entry without stacking notes"
checkpoint go '- resume here (r3): phase 4'
old_turn go 30
sed -i "s/^go\t.*/go\t\t$(tmux list-panes -t claude:go -F '#{window_id}' | head -1)\t$(tmux list-panes -t claude:go -F '#{pane_id}' | head -1)\t0\tgo-r2.md/" "$ST/tree.tsv"
tmux kill-window -t claude:go 2>/dev/null
sed -i '/^go\t/d' "$ST/tree.tsv"
rm -f "$HOME"/.claude/sessions/*go*.json
lane go go-r2.md; sleep 2
pass
check "go-r3.md is written" [ -f "$SC/go-r3.md" ]
check "..one relaunch note" [ "$(grep -c '^\[muxtopus relaunch\]' "$SC/go-r3.md")" = 1 ]
check "..naming r3" grep -q 'run r3' "$SC/go-r3.md"
check "..the brief kept once" [ "$(grep -cx 'The original brief of go.' "$SC/go-r3.md")" = 1 ]

printf '%s passed, %s failed\n' "$PASSES" "$FAILS"
sb_cleanup
[ "$FAILS" = 0 ]
