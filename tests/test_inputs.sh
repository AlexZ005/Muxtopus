#!/usr/bin/env bash
# A BRIEF DECLARES ITS INPUTS (`inputs:` in a schedule entry), and the
# orchestrator has an address (`mux-send orchestrator`).
#
#  - an entry whose declared input is missing on the machine that would run
#    it is NOT started: `blocked: inputs missing: ...`, the orchestrator told
#    once, launched on the first pass that finds them all -- here, and for a
#    `host:` entry asked of that host before the hand-over;
#  - a path that may never be listed (a security or private tree, a sec
#    lane's handover, an absolute path, `..`) stalls the entry and fails
#    mux-lint;
#  - `--sync-inputs` copies a host: entry's inputs there, never a private
#    path -- not by name, not inside a listed folder, not through a link;
#  - `mux-send orchestrator` goes to MUXTOPUS_ORCHESTRATOR: a window here, or
#    <host>/<window> there; unset, it says which key to set.
#
#   bash tests/test_inputs.sh
#
# THE FAR HOST is a second sandbox home behind a fake ssh, as in
# tests/test_pc_lanes.sh. Nothing here reaches a real host or the real tmux.
SB_SOCKET="mxinputs$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="${INPUTS_WATCHDOG:-$REPO/claude-watchdog.sh}"; MS="$REPO/mux-send"
ST="$XDG_STATE_HOME/claude-watchdog"; SC="$HOME/.code/schedules"; HO="$HOME/.code/handovers"; RT="$HOME/.code"
PC="$SB/pc"; PST="$PC/.local/state/claude-watchdog"; PSC="$PC/.code/schedules"; PHO="$PC/.code/handovers"
PSOCK="mxinputsfar-$$"
mkdir -p "$ST" "$SC" "$HO" "$PST" "$PSC/templates" "$PHO/done" "$PC/.config/muxtopus" "$PC/.local/state/muxtopus/stats" "$HOME/.claude/projects/p"
printf 'MUXTOPUS_HOME="%s"\nMUXTOPUS_TMUX_SOCKET=%s\nWATCHDOG_REPORT=off\n' "$PC/.code" "$PSOCK" > "$PC/.config/muxtopus/config"
: > "$PST/enabled"
REAL_TMUX="$(command -v -p tmux 2>/dev/null || PATH=/usr/bin:/bin command -v tmux)"
"$REAL_TMUX" -L "$PSOCK" -f /dev/null new-session -d -s claude -n status "sleep 900"
"$REAL_TMUX" -L "$PSOCK" new-window -d -t claude: -n farorch "cat >> '$PC/heard-farorch'"
trap '"$REAL_TMUX" -L "$PSOCK" kill-server 2>/dev/null; sb_cleanup' EXIT
cat > "$HOME/.config/muxtopus/hosts.conf" <<'HOSTS'
[pc]
ssh = tester@pc.invalid
lanes = 4
HOSTS
PATH_FAR="$(dirname "$REAL_TMUX"):/usr/local/bin:/usr/bin:/bin"
cat > "$SB/bin/ssh" <<FAKE
#!/usr/bin/env bash
target=""; check=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o|-p|-i|-l) shift 2 ;;
    -O) check=1; shift 2 ;;
    -*) shift ;;
    *) target="\$1"; shift; break ;;
  esac
done
[ "\$check" = 1 ] && exit 0
[ \$# = 0 ] && exit 0
cmd="\$*"; H='$HOME'; X='$PC'; cmd="\${cmd//"\$H"/"\$X"}"
cd '$PC' || exit 255
exec env -i HOME='$PC' PATH='$PATH_FAR' USER=tester LANG=C.UTF-8 MUX_SEND_DELAY=0.3 bash -c "\$cmd"
FAKE
chmod +x "$SB/bin/ssh"
export MUX_SEND_DELAY=0.3

setkey() { sed -i "/^$1=/d" "$MUXTOPUS_CONFIG"; printf '%s=%s\n' "$1" "$2" >> "$MUXTOPUS_CONFIG"; }
unkey() { sed -i "/^$1=/d" "$MUXTOPUS_CONFIG"; }
pass() { "$W" --once >/dev/null 2>&1; }
heard() { cat "$HOME/heard-$1" 2>/dev/null; }
entry() {  # entry FILE [header lines...]
  local f="$SC/$1.md" slug="$1"; shift
  { printf 'type: work\nat: 2026-01-01 00:00\ntitle: %s\nslug: %s\ncwd: %s\nstatus: pending\n' "$slug" "$slug" "$HOME"
    printf '%s\n' "$@"; printf -- '---\nhello from the test\n'; } > "$f"
}
field() { awk -v k="$2" '/^---$/{exit} index($0, k": ")==1{print substr($0, length(k)+3); exit}' "$1"; }
verdict() { awk -F'\t' -v b="$1.md" '$1==b{print $2}' "$ST/sched-why.tsv"; }
why() { awk -F'\t' -v b="$1.md" '$1==b{print $3}' "$ST/sched-why.tsv"; }
opened() { tmux list-windows -t claude -F '#{window_name}' | grep -qx "$1"; }
cat > "$SB/lane.sh" <<'LANE'
#!/bin/bash
printf '{"pid":%s,"sessionId":"sid-%s","cwd":"%s","version":"0","status":"idle","kind":"interactive","tmux":"x:@0.%s"}\n' \
  $$ "$1" "$2" "$TMUX_PANE" > "$HOME/.claude/sessions/$$.json"
cd "$2"; printf '● ready\n❯ \n'
exec cat >> "$HOME/heard-$1"
LANE
chmod +x "$SB/lane.sh"
tmux new-session -d -s claude -n home -x 220 -y 40 "sleep 900"
for l in orch boss; do
  mkdir -p "$SB/work/$l"; tmux new-window -d -t claude: -n "$l" "$SB/lane.sh $l $SB/work/$l"
done
sleep 1
for l in orch boss; do
  printf '%s\t\t%s\t%s\t%s\t%s.md\n' "$l" "$(tmux display-message -p -t "claude:$l" '#{window_id}')" \
    "$(tmux display-message -p -t "claude:$l" '#{pane_id}')" "$(date +%s)" "$l" >> "$ST/tree.tsv"
  printf '# %s\n' "$l" > "$HO/STATUS-$l.md"
done
"$W" --on >/dev/null
printf '● ready\n❯ \n' > "$HOME/fake-screen"
mkdir -p "$RT/plans" "$RT/notes"; echo plan > "$RT/plans/a.md"

echo "== mux-send orchestrator: this machine's configured window"
"$MS" orchestrator "is anybody there" 2>"$SB/ms.err"; rc=$?
check "not configured, no window of that name: exit 2" [ "$rc" = 2 ]
check "..and it says which key to set" grep -q 'set MUXTOPUS_ORCHESTRATOR' "$SB/ms.err"
setkey MUXTOPUS_ORCHESTRATOR claude:boss
"$MS" orchestrator "a line for the boss"; rc=$?
check "configured: the line reaches that window" [ "$rc" = 0 ] && grep -q 'a line for the boss' <<<"$(heard boss)"
check "..and no other" bash -c "! grep -q 'a line for the boss' '$HOME/heard-orch' 2>/dev/null"
setkey MUXTOPUS_ORCHESTRATOR pc/claude:farorch
"$MS" orchestrator "a line across machines"; rc=$?
sleep 1
check "<host>/<window>: typed into the window on that host" [ "$rc" = 0 ] && grep -q 'a line across machines' "$PC/heard-farorch"
setkey MUXTOPUS_ORCHESTRATOR nohost/claude:2
"$MS" orchestrator x 2>"$SB/ms.err"; rc=$?
check "a host hosts.conf does not have: exit 2, said" [ "$rc" = 2 ] && grep -q "no host 'nohost' in hosts.conf" "$SB/ms.err"
setkey MUXTOPUS_ORCHESTRATOR pc/orchestrator
"$MS" orchestrator x 2>"$SB/ms.err"; rc=$?
check "<host>/orchestrator would only ask again there: refused" [ "$rc" = 2 ] && grep -q 'give the window' "$SB/ms.err"
setkey MUXTOPUS_ORCHESTRATOR claude:gone
"$MS" orchestrator x 2>"$SB/ms.err"; rc=$?
check "a configured window that is not open: exit 2, the key named" [ "$rc" = 2 ] && grep -q "no pane 'claude:gone'.*MUXTOPUS_ORCHESTRATOR=claude:gone" "$SB/ms.err"
setkey MUXTOPUS_ORCHESTRATOR claude:boss

echo "== inputs: here -- one missing, the lane is not started"
entry loc "parent: orch" "inputs: plans/a.md, notes/b.md"
pass
check "the entry stays pending" [ "$(field "$SC/loc.md" status)" = pending ]
check "..no window was opened" bash -c "! tmux list-windows -t claude -F '#{window_name}' | grep -qx loc"
check "the dashboard's verdict: blocked" [ "$(verdict loc)" = blocked ]
check "..naming the missing one and only it" grep -q '^blocked: inputs missing: notes/b.md (1 of 2, under ~/.code)$' <<<"$(why loc)"
check "..and the log" grep -q 'schedule loc.md: blocked: inputs missing: notes/b.md' "$ST/log"
sleep 1
check "the orchestrator window is told" [ "$(heard boss | grep -c 'Lane loc is NOT started -- blocked: inputs missing: notes/b.md')" = 1 ]
check "..not the parent: the orchestrator has an address" bash -c "! grep -q 'Lane loc is NOT started' '$HOME/heard-orch' 2>/dev/null"
pass; pass; sleep 1
check "told ONCE, whatever the passes" [ "$(heard boss | grep -c 'Lane loc is NOT started')" = 1 ]
check "--check lists the inputs and which one would hold it" bash -c "'$W' --check loc 2>&1 | grep -q 'notes/b.md   (not here now' && '$W' --check loc 2>&1 | grep -q 'plans/a.md   (here)'"
check "mux-lint has nothing against a missing file (it may arrive)" "$REPO/mux-lint" schedule "$SC/loc.md"
echo notes > "$RT/notes/b.md"; pass
check "the file arrives: launched on the next pass" [ "$(field "$SC/loc.md" status)" = launched ] && opened loc
check "..and the told-ledger forgets it" bash -c "! grep -q '^loc.md' '$ST/inputs-told' 2>/dev/null"

echo "== no orchestrator configured: the entry's parent hears it"
unkey MUXTOPUS_ORCHESTRATOR
entry noaddr "parent: orch" "inputs: notes/never.md"
pass; sleep 1
check "blocked" [ "$(verdict noaddr)" = blocked ]
check "the parent window is told instead" [ "$(heard orch | grep -c 'Lane noaddr is NOT started')" = 1 ]
rm -f "$SC/noaddr.md"
setkey MUXTOPUS_ORCHESTRATOR claude:boss

echo "== a path that may never be listed"
mkdir -p "$RT/sec-vault" "$RT/.private-sec"; echo key > "$RT/sec-vault/k.md"; echo s > "$HO/STATUS-sec-audit.md"
n=0
for bad in "sec-vault/k.md" "plans/sec-notes/x.md" ".private-sec/x" "handovers/STATUS-sec-audit.md" "handovers/done/STATUS-sec-audit.md" "/etc/hostname" "../outside.md" "plans/../../outside.md" "~/x.md" 'plans/*.md'; do
  n=$(( n + 1 )); entry "bad$n" "inputs: plans/a.md, $bad"
done
pass
ok=1; for i in $(seq 1 "$n"); do [ "$(verdict "bad$i")" = stalled ] && [ "$(field "$SC/bad$i.md" status)" = pending ] || { ok=0; echo "    bad$i: $(verdict "bad$i") $(why "bad$i")"; }; done
check "each of the $n is STALLED, never launched -- although the file exists" [ "$ok" = 1 ]
check "..a security tree is called private" grep -q 'STALLED: inputs: sec-vault/k.md -- private: sec-vault is a security or private tree' <<<"$(why bad1)"
check "..a sec lane's handover too" grep -q 'private: STATUS-sec-audit.md belongs to a security lane' <<<"$(why bad4)"
check "..an absolute path, a .. and a wildcard say what they are" bash -c "grep -q 'an absolute path' <<<\"$(why bad6)\" && grep -q 'a .. component' <<<\"$(why bad7)\" && grep -q 'wildcards' <<<\"$(why bad10)\""
check "nobody is told to go and fetch a private path" bash -c "! grep -q 'Lane bad' '$HOME/heard-boss'"
out="$("$REPO/mux-lint" schedule "$SC/bad1.md" 2>&1)"; rc=$?
check "mux-lint refuses it (exit 1)" [ "$rc" = 1 ] && grep -q 'inputs: sec-vault/k.md is refused: private' <<<"$out"
out="$("$REPO/mux-lint" schedule "$SC/bad7.md" 2>&1)"; rc=$?
check "..and a path that leaves the root" [ "$rc" = 1 ] && grep -q 'inputs: ../outside.md is refused' <<<"$out"
rm -f "$SC"/bad*.md

echo "== inputs: on another host -- asked there before the hand-over"
mkdir -p "$RT/bundle"; echo ok > "$RT/bundle/ok.md"; echo s > "$RT/bundle/STATUS-sec-x.md"; mkdir -p "$RT/bundle/sec-deep"; echo s > "$RT/bundle/sec-deep/z"
entry far1 "host: pc" "parent: orch" "inputs: plans/a.md bundle"
pass; sleep 1
check "the entry here stays pending" [ "$(field "$SC/far1.md" status)" = pending ]
check "..and nothing was handed over" [ ! -f "$PSC/far1.md" ]
check "blocked, naming the host and both paths" grep -q '^blocked: inputs missing on pc: plans/a.md, bundle (2 of 2' <<<"$(why far1)"
check "the orchestrator is told, with the command that copies them" bash -c "grep 'Lane far1 is NOT started' '$HOME/heard-boss' | grep -q -- '--sync-inputs $SC/far1.md'"

echo "== --sync-inputs: by hand, and never a private path"
ln -s ../sec-vault/k.md "$RT/plans/link.md"
entry far2 "host: pc" "inputs: plans/a.md, sec-vault/k.md, plans/link.md, notes/nowhere.md"
out="$("$W" --sync-inputs "$SC/far2.md" 2>&1)"; rc=$?
check "a list with a private path: exit 1" [ "$rc" = 1 ]
check "..the private one refused by name" grep -q '^refused  sec-vault/k.md -- private' <<<"$out"
check "..a link that resolves into a private tree refused too" grep -q '^refused  plans/link.md -- it resolves to sec-vault/k.md' <<<"$out"
check "..one missing here said so" grep -q '^not here notes/nowhere.md' <<<"$out"
check "..the ordinary one copied" grep -q '^copied   plans/a.md -> pc' <<<"$out" && [ "$(cat "$PC/.code/plans/a.md")" = plan ]
check "..and nothing private reached the host" bash -c "[ ! -e '$PC/.code/sec-vault' ] && [ ! -e '$PC/.code/plans/link.md' ]"
rm -f "$SC/far2.md"
out="$("$W" --sync-inputs far1 2>&1)"; rc=$?
check "by slug, a clean list: exit 0" [ "$rc" = 0 ] && grep -q '^copied   bundle -> pc' <<<"$out"
check "a listed folder arrives" [ -f "$PC/.code/bundle/ok.md" ]
check "..without the private names inside it" bash -c "[ ! -e '$PC/.code/bundle/STATUS-sec-x.md' ] && [ ! -e '$PC/.code/bundle/sec-deep' ]"
"$W" --sync-inputs loc >/dev/null 2>"$SB/sync.err"; rc=$?
check "an entry that runs here: nothing to copy (exit 2)" [ "$rc" = 2 ] && grep -q 'runs on this machine' "$SB/sync.err"
pass
check "the inputs are there now: the entry is handed over" [ "$(field "$SC/far1.md" status)" = launched ] && [ -f "$PSC/far1.md" ]
check "..and the copy keeps its inputs: (that host's watchdog asks again)" grep -q '^inputs: plans/a.md bundle$' "$PSC/far1.md"

echo "== an entry without inputs: is launched as before"
entry plain "parent: orch"
pass
check "launched" [ "$(field "$SC/plain.md" status)" = launched ] && opened plain

echo "== the config key"
check "MUXTOPUS_ORCHESTRATOR is a config key" grep -q '^MUXTOPUS_ORCHESTRATOR=' "$REPO/profile.sh"

sb_done
