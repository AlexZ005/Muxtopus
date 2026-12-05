#!/usr/bin/env bash
# A QUESTION MENU NOBODY ANSWERS: menu_scan, the `asking` state, ask_pass and
# mux-send's refusal.
#
#   bash tests/test_asking.sh
#
# WHY. MEASURED on 2026-12-05: a lane sat 3.7 h on an AskUserQuestion menu
# while the watchdog published it as `idle` and nobody was told.
#
# The windows are faked as in test_stall_reports.sh; the daemon is not. Time is
# faked by moving the ledger's "first seen" back.
SB_SOCKET="mxasking$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="$REPO/claude-watchdog.sh"
ST="$XDG_STATE_HOME/claude-watchdog"; HO="$HOME/.code/handovers"
WK="$SB/work"; mkdir -p "$ST" "$WK" "$HOME/.claude/projects/p"
printf 'BACKEND=telegram\nTELEGRAM_TOKEN=111:GOOD\nTELEGRAM_CHAT=4242\n' > "$CLAUDE_NOTIFY_CONF"
chmod 600 "$CLAUDE_NOTIFY_CONF"
cp "$REPO/tests/fixtures/prompts/ask-menu.txt" "$SB/menu.txt"

cat > "$SB/lane.sh" <<LANE
#!/bin/bash
printf '{"pid":%s,"sessionId":"sid-%s","cwd":"%s","version":"0","status":"idle","kind":"interactive","tmux":"x:@0.%s"}\\n' \\
  \$\$ "\$1" "\$2" "\$TMUX_PANE" > "\$HOME/.claude/sessions/\$\$.json"
case "\$3" in
  menu)   cat "$SB/menu.txt" ;;
  quoted) cat "$SB/menu.txt"; printf '● done\\n──────\\n❯ \\n──────\\n  ? for shortcuts\\n' ;;
  *)      printf '● ready\\n❯ \\n' ;;
esac
[ "\$3" = listen ] && exec cat >> "\$HOME/heard-\$1"
exec sleep 900
LANE
chmod +x "$SB/lane.sh"
lane() { local d="$WK/$1"; mkdir -p "$d"; tmux new-window -d -t claude: -n "$1" "$SB/lane.sh $1 $d ${2:-none}"; }
pane_of() { tmux list-panes -t "claude:$1" -F '#{pane_id}'; }
tree() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "${2:-}" "$(tmux list-panes -t "claude:$1" -F '#{window_id}')" \
    "$(pane_of "$1")" "$(date +%s)" "$1.md" >> "$ST/tree.tsv"
}
pass() { "$W" --once >/dev/null 2>&1; }
state() { awk -F'\t' -v n="$1" '$2==n{print $6}' "$ST/status.tsv"; }
heard() { cat "$HOME/heard-$1" 2>/dev/null; }
nheard() { heard "$1" | grep -c 'at a question nobody'; }
nphone() { sb_calls sendMessage | jq -r .text | grep -c 'still asking'; }
age() { awk -F'\t' -v OFS='\t' -v t=$(( $(date +%s) - $1 * 60 )) '{$4 = t} 1' "$ST/asking.tsv" > "$ST/a.tmp" && mv "$ST/a.tmp" "$ST/asking.tsv"; }

tmux new-session -d -s claude -n home -x 100 -y 40 "sleep 900"
"$W" --on >/dev/null
lane orch listen; lane ask menu; lane quote quoted
printf '# ask\n' > "$HO/STATUS-ask.md"
sleep 2
tree orch; tree ask orch
pass

echo "== a young menu is a question, not idle"
check "state is waiting" [ "$(state ask)" = waiting ]
check "a quoted footer above an input box is not a menu" [ "$(state quote)" != waiting ]
check "nobody told yet" [ "$(nheard orch)" = 0 ]

echo "== mux-send will not type into a menu"
out="$("$REPO/mux-send" "$(pane_of ask)" hello 2>&1)"; rc=$?
check "refused" [ "$rc" = 1 ]
check "..saying why" grep -q 'question menu' <<<"$out"

echo "== 15 minutes: asking, and the parent hears once"
age 16; pass; sleep 1
check "state is asking" [ "$(state ask)" = asking ]
check "orch heard it once" [ "$(nheard orch)" = 1 ]
check "..with the lane and where it is" grep -qF 'lane ask (claude:' <<<"$(heard orch)"
check "..the question's first line" grep -qF '"Which store should the settings move to?"' <<<"$(heard orch)"
check "..and no permission-prompt report beside it" [ "$(heard orch | grep -c 'permission or question prompt')" = 0 ]
check "the phone not yet" [ "$(nphone)" = 0 ]
pass; sleep 1
check "no repeat" [ "$(nheard orch)" = 1 ]

echo "== 60 minutes: the phone, once"
age 61; pass
check "the phone heard once" [ "$(nphone)" = 1 ]
pass
check "no repeat to the phone" [ "$(nphone)" = 1 ]
check "orch still once" [ "$(nheard orch)" = 1 ]

echo "== answered: the ledger forgets"
tmux respawn-pane -k -t "$(pane_of ask)" "$SB/lane.sh ask $WK/ask none"; sleep 2
pass
check "not asking any more" [ "$(state ask)" != asking ]
check "ledger gone" [ ! -f "$ST/asking.tsv" ]

echo "== MUXTOPUS_ORCHESTRATOR wins over the parent"
lane boss listen; sleep 1
printf 'MUXTOPUS_ORCHESTRATOR=%s\n' "$(pane_of boss)" >> "$MUXTOPUS_CONFIG"
lane ask2 menu; sleep 2; tree ask2 orch
pass; age 20; pass; sleep 1
check "the orchestrator window heard" [ "$(nheard boss)" = 1 ]
check "..not the parent" [ "$(nheard orch)" = 1 ]

printf '%s passed, %s failed\n' "$PASSES" "$FAILS"
sb_cleanup
[ "$FAILS" = 0 ]
