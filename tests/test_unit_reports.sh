#!/usr/bin/env bash
# FAILING UNITS: hosts.conf `watch_units` names systemd user units, and one
# that has failed WATCHDOG_REPORT_UNIT_FAILS runs in a row is a `unit` report
# (units_pass, report_collect) -- to WATCHDOG_REPORT_UNIT_PARENT, else the
# phone -- and a --health row.
#
#   bash tests/test_unit_reports.sh
#
# WHY. MEASURED on 2026-12-02: a lane host's 15-minute poll failed 196 runs
# in a row over three days, and nothing told anybody.
#
# THE JOURNAL IS FAKED, THE DAEMON IS NOT: `journalctl` on the sandbox PATH
# prints $SB/journal-<unit>, in journalctl's short-unix form. The units are
# [local]'s, so no ssh is involved; a host's units take the same probe over
# its ssh.
#
# COUNTERFACTUAL: against origin/main's watchdog (UNITS_WATCHDOG=...) no
# units.tsv is written and nobody hears of the unit.
SB_SOCKET="mxunits$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="${UNITS_WATCHDOG:-$REPO/claude-watchdog.sh}"
ST="$XDG_STATE_HOME/claude-watchdog"; HO="$HOME/.code/handovers"; WK="$SB/work"
mkdir -p "$ST" "$WK"
printf 'BACKEND=telegram\nTELEGRAM_TOKEN=111:GOOD\nTELEGRAM_CHAT=4242\n' > "$CLAUDE_NOTIFY_CONF"
chmod 600 "$CLAUDE_NOTIFY_CONF"
setkey() { sed -i "/^$1=/d" "$MUXTOPUS_CONFIG"; printf '%s=%s\n' "$1" "$2" >> "$MUXTOPUS_CONFIG"; }
HOSTS="$(dirname "$MUXTOPUS_CONFIG")/hosts.conf"

cat > "$SB/bin/journalctl" <<JEOF
#!/bin/sh
# journalctl --user -u NAME.service ...: the faked journal of that unit
while [ \$# -gt 0 ]; do [ "\$1" = -u ] && { u="\$2"; break; }; shift; done
cat "$SB/journal-\$u" 2>/dev/null
JEOF
chmod +x "$SB/bin/journalctl"
T0=$(( $(date +%s) - 7200 ))
J="$SB/journal-demo.service"
run_ok()   { printf '%s h systemd[2]: Starting demo.service - demo poll...\n%s h demo[5]: polled\n%s h systemd[2]: demo.service: Deactivated successfully.\n%s h systemd[2]: Finished demo.service - demo poll.\n' "$1" "$1" "$1" "$1" >> "$J"; }
run_fail() { printf '%s h systemd[2]: Starting demo.service - demo poll...\n%s h git[7]: fatal: bad object refs/remotes/origin/topic\n%s h git[6]: error: the remote did not send all necessary objects\n%s h systemd[2]: demo.service: Control process exited, code=exited, status=1/FAILURE\n%s h systemd[2]: demo.service: Failed with result '"'"'exit-code'"'"'.\n' "$1" "$1" "$1" "$1" "$1" >> "$J"; }
# The probe reads every UNITS_EVERY_MIN: make the last reading old.
stale() { [ -f "$ST/units.tsv" ] && touch -d '-10 minutes' "$ST/units.tsv"; }
pass() { stale; "$W" --once >/dev/null 2>&1; }
phone() { sb_calls sendMessage | jq -r .text; }
nphone() { phone | grep -c "$1"; }
heard() { cat "$HOME/heard-$1" 2>/dev/null; }

unset TMUX
tmux new-session -d -s claude -n home -x 220 -y 40 "sleep 900"
"$W" --on >/dev/null
printf '[local]\nwatch_units = demo, bad;name, quiet\n' > "$HOSTS"

echo "== below the threshold: counted, not reported"
run_ok $T0; run_fail $(( T0 + 900 )); run_fail $(( T0 + 1800 )); run_fail $(( T0 + 2700 ))
pass
check "units.tsv counts 3 failed runs in a row" grep -q $'^demo\t3\t'"$(( T0 + 900 ))"$'\t'"$T0"$'\t' "$ST/units.tsv"
check "..a unit with no journal lines is 0, not reported" grep -q $'^quiet\t0\t-\t-\t-\t-$' "$ST/units.tsv"
check "..the bad name is skipped, and logged" bash -c "! cut -f1 '$ST/units.tsv' | grep -q bad && grep -q \"watch_units for local: 'bad;name' not a unit name\" '$ST/log'"
check "..and the phone hears nothing" [ "$(nphone 'unit demo')" = 0 ]

echo "== the fourth failure in a row: the phone hears it, once"
run_fail $(( T0 + 3600 ))
pass
check "the phone hears 'unit demo'" [ "$(nphone 'unit demo: failed 4 runs in a row on local')" = 1 ]
check "..with the run's fatal line, not its error summary" grep -q 'fatal: bad object refs/remotes/origin/topic' <<<"$(phone)"
check "..and when it last succeeded" grep -q "(last success $(date -d "@$T0" '+%m-%d %H:%M'))" <<<"$(phone)"
n=$(grep -c "'bad;name' not a unit name" "$ST/log")
"$W" --once >/dev/null 2>&1
check "the next pass does not say it again" [ "$(nphone 'unit demo')" = 1 ]
check "..nor logs the bad name again before the journal is read again" [ "$(grep -c "'bad;name' not a unit name" "$ST/log")" = "$n" ]
out="$("$W" --health 2>&1)"; rc=$?
check "--health lists it, and exits 1" bash -c "[ $rc = 1 ] && grep -qE '^unit +demo +- .*failed 4 runs in a row on local' <<<\"\$1\"" _ "$out"

echo "== a run under way is said"
printf '%s h systemd[2]: Starting demo.service - demo poll...\n' $(( T0 + 4500 )) >> "$J"
pass
out="$("$W" --health 2>&1)"
check "--health: still 4, and a run is under way" grep -q "failed 4 runs in a row.*a run is under way since $(date -d "@$(( T0 + 4500 ))" '+%m-%d %H:%M')" <<<"$out"

echo "== a success resets it"
printf '%s h systemd[2]: demo.service: Deactivated successfully.\n%s h systemd[2]: Finished demo.service - demo poll.\n' $(( T0 + 4600 )) $(( T0 + 4600 )) >> "$J"
pass
check "units.tsv: 0 in a row" grep -q $'^demo\t0\t-\t'"$(( T0 + 4600 ))" "$ST/units.tsv"
check "--health has no unit row" bash -c "! \"\$1\" --health 2>&1 | grep -q '^unit '" _ "$W"

echo "== WATCHDOG_REPORT_UNIT_PARENT: that window hears it"
cat > "$SB/listen.sh" <<LEOF
#!/bin/bash
printf '{"pid":%s,"sessionId":"sid-orch","cwd":"%s","version":"0","status":"idle","kind":"interactive","tmux":"x:@0.%s"}\\n' \\
  \$\$ "$WK" "\$TMUX_PANE" > "\$HOME/.claude/sessions/\$\$.json"
printf '● ready\\\\n❯ \\\\n'
exec cat >> "\$HOME/heard-orch"
LEOF
chmod +x "$SB/listen.sh"
tmux new-window -d -t claude: -n orch "$SB/listen.sh"
printf '# orch\n' > "$HO/STATUS-orch.md"; sleep 2
printf '%s\t\t%s\t%s\t%s\t%s\n' orch "$(tmux display-message -p -t claude:orch '#{window_id}')" \
  "$(tmux display-message -p -t claude:orch '#{pane_id}')" "$(date +%s)" orch.md >> "$ST/tree.tsv"
setkey WATCHDOG_REPORT_UNIT_PARENT orch
for i in 1 2 3 4; do run_fail $(( T0 + 4600 + i * 60 )); done
pass; sleep 1
check "orch hears the unit, as a machine report" grep -q 'MUXTOPUS watchdog .*unit demo: failed 4 runs in a row on local since' <<<"$(heard orch)"
check "..a NEW episode, so said at once" [ "$(heard orch | grep -c 'unit demo')" = 1 ]
check "..and the phone does not hear this one" [ "$(nphone 'unit demo')" = 1 ]

echo "== off, and no journalctl"
setkey WATCHDOG_REPORT_UNIT_FAILS 0
pass
check "WATCHDOG_REPORT_UNIT_FAILS=0: the file is no longer refreshed or judged" bash -c "! \"\$1\" --health 2>&1 | grep -q '^unit '" _ "$W"
setkey WATCHDOG_REPORT_UNIT_FAILS 4
rm -f "$SB/bin/journalctl" "$ST/units.tsv"
if command -v journalctl >/dev/null 2>&1; then
  echo "  (skipped: this machine has its own journalctl on PATH)"
else
  pass
  check "no journalctl: a row of '-', and nothing reported" bash -c "grep -q \$'^demo\t-\t' '$ST/units.tsv' && ! \"\$1\" --health 2>&1 | grep -q '^unit '" _ "$W"
fi
printf '# nothing watched\n' > "$HOSTS"; pass
check "no watch_units: units.tsv is removed" [ ! -e "$ST/units.tsv" ]

echo "== the config keys"
check "both knobs are config keys" bash -c "for k in WATCHDOG_REPORT_UNIT_FAILS WATCHDOG_REPORT_UNIT_PARENT; do grep -q \"^\$k=\" '$REPO/profile.sh' || exit 1; done"

sb_done
