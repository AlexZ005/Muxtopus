#!/usr/bin/env bash
# A HOST THAT TAKES NO LANES is refused where the entry is written: mux-lint,
# --check and the held verdict (host_refuses_lanes).
#
#   bash tests/test_host_lanes.sh
#
# WHY. MEASURED on 2026-12-05: an entry sat `held: deck takes no lanes` and
# nothing had said so when it was written.
SB_SOCKET="mxhostlanes$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="$REPO/claude-watchdog.sh"
ST="$XDG_STATE_HOME/claude-watchdog"; SC="$HOME/.code/schedules"
CONF="$HOME/.config/muxtopus/hosts.conf"
mkdir -p "$ST" "$SB/work"
entry() {  # entry NAME [host]
  { printf 'type: work\nat: 2026-01-01 00:00\ncwd: %s\nstatus: pending\n' "$SB/work"
    [ -n "${2:-}" ] && printf 'host: %s\n' "$2"
    printf -- '---\nbrief\n'; } > "$SC/$1.md"
}
lint() { "$REPO/mux-lint" schedule "$SC/$1.md" 2>&1; }

printf '[deck]\nssh = lanes@192.0.2.10\n[pc]\nssh = lanes@192.0.2.11\nlanes = 4\n' > "$CONF"
entry bad deck; entry typo dekc; entry good pc; entry here local; entry unset

echo "== a host with no lanes ="
out="$(lint bad)"; rc=$?
check "refused" [ "$rc" = 1 ]
check "..naming the hosts that do" grep -q 'deck takes no lanes.*hosts that do: local, pc' <<<"$out"
out="$(lint typo)"; rc=$?
check "a host hosts.conf does not have, the same" [ "$rc" = 1 ]
check "a lane host passes" lint good
check "host: local passes" lint here
check "no host: passes" lint unset

echo "== this machine takes none: [local] lanes = 0"
printf '[local]\nlanes = 0\n' >> "$CONF"
out="$(lint here)"; rc=$?
check "host: local refused" [ "$rc" = 1 ]
check "..naming only the others" grep -q 'this machine takes no lanes.*hosts that do: pc$' <<<"$out"
out="$(lint unset)"; rc=$?
check "an entry with no host: too" [ "$rc" = 1 ]

echo "== a launched entry is history, not a problem"
sed -i 's/^status: pending/status: launched/' "$SC/bad.md"
check "not flagged" lint bad

echo "== MUXTOPUS_LANE_HOST resolves the same way"
printf 'MUXTOPUS_LANE_HOST=deck\n' >> "$MUXTOPUS_CONFIG"
out="$(lint unset)"; rc=$?
check "refused as deck" grep -q 'deck takes no lanes' <<<"$out"
sed -i '/^MUXTOPUS_LANE_HOST/d' "$MUXTOPUS_CONFIG"

echo "== the scheduler holds it with the same sentence"
tmux new-session -d -s claude -n home -x 100 -y 40 "sleep 900"
"$W" --on >/dev/null
rm -f "$SC/good.md" "$SC/typo.md"
"$W" --once >/dev/null 2>&1
check "held" grep -qE $'^here\\.md\theld\theld: this machine takes no lanes' "$ST/sched-why.tsv"
check "..still pending" grep -qx 'status: pending' "$SC/here.md"

printf '%s passed, %s failed\n' "$PASSES" "$FAILS"
sb_cleanup
[ "$FAILS" = 0 ]
