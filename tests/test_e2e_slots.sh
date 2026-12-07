#!/usr/bin/env bash
# e2e-slot's slot COUNT: MUXTOPUS_E2E_SLOTS (or E2E_SLOTS for one run), and
# its REMOTE slots: MUXTOPUS_E2E_REMOTE, the health check, MUXTOPUS_E2E_PREFER,
# --local, and --exclusive holding them too.
#
#   bash tests/test_e2e_slots.sh
#
# WHY. Two slots were right for the box e2e-slot was written on and wrong for
# a bigger one, and a budget that lets twelve lanes run queued most of them
# here. The count is a knob now; these cases hold what it must not break: the
# two-slot files are still slot A and B (an old e2e-slot and a new one share
# them), --exclusive holds every slot, and a full house still exits 75.
#
# Private lock files (E2E_SLOT_LOCK) and a scratch HOME: nothing here can
# take a slot a real lane is waiting for.
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd -P)"
ES="$REPO/e2e-slot"
T="$(mktemp -d "${TMPDIR:-/tmp}/mxslots-XXXXXX")"
HEALTH_PID=""
trap '[ -n "$HEALTH_PID" ] && kill "$HEALTH_PID" 2>/dev/null; rm -rf "${T:?}"' EXIT
export HOME="$T/home" XDG_CONFIG_HOME="$T/home/.config" MUXTOPUS_CONFIG="$T/home/.config/muxtopus/config"
unset E2E_SLOTS E2E_REMOTE E2E_PREFER E2E_REMOTE_GPU E2E_GPU_ALL PW_GPU_ALL PW_REMOTE_GPU MUXTOPUS_E2E_GPU_ALL MUXTOPUS_E2E_SLOTS MUXTOPUS_E2E_REMOTE MUXTOPUS_E2E_PREFER MUXTOPUS_E2E_REMOTE_GPU NODE_OPTIONS MUXTOPUS_HOME MUXTOPUS_DIR CLAUDE_CONFIG_DIR
# Run from a lane's pane, e2e-pause names the window ("paused by <lane>"),
# not "owner", and the pause cases failed there while passing in CI.
unset TMUX TMUX_PANE MUXTOPUS_SLUG E2E_LANE E2E_REMOTE_ONLY E2E_SLOT_PC MUXTOPUS_E2E_REMOTE_ONLY
mkdir -p "$HOME/.config/muxtopus"; : > "$MUXTOPUS_CONFIG"
export E2E_SLOT_LOCK="$T/lock"
FAILS=0; PASSES=0
check() { local what="$1"; shift; if "$@"; then PASSES=$((PASSES+1)); echo "  ok   $what"; else FAILS=$((FAILS+1)); echo "  FAIL $what"; fi; }

# hold N: N runs that each take a slot and sit on it; their letters in $T/got
# (local slots first, so a remote slot configured below stays free, and their
# pids kept: a plain `wait` would also wait for the stand-in health server)
HOLDS=()
hold() { local i; : > "$T/got"; HOLDS=()
  for i in $(seq 1 "$1"); do E2E_PREFER=local "$ES" -- bash -c 'echo "$E2E_SLOT" >> "$1"; sleep 4' _ "$T/got" & HOLDS+=($!); done
  sleep 1.5; }
unhold() { wait "${HOLDS[@]}"; }

echo "== --help prints the header, and takes no slot"
out="$("$ES" --help 2>&1)"; rc=$?
check "--help exits 0 with the usage line" bash -c '[ "$1" = 0 ] && grep -q "e2e-slot \[--exclusive\]" <<<"$2"' _ "$rc" "$out"
check "..and ran nothing (no lock file made)" [ ! -e "$T/lock" ]

echo "== the default is two: A and B, and a third waits"
hold 2
check "two runs got A and B" [ "$(sort "$T/got" | paste -sd, -)" = "A,B" ]
"$ES" --wait 1 -- true; rc=$?
check "a third, with both held, exits 75" [ "$rc" = 75 ]
check "..and the two locks are the classic files" bash -c "[ -f '$T/lock' ] && [ -f '$T/lock.b' ] && [ ! -e '$T/lock.c' ]"
wait

echo "== MUXTOPUS_E2E_SLOTS=3 in the config: three at once"
printf 'MUXTOPUS_E2E_SLOTS=3\n' > "$MUXTOPUS_CONFIG"
hold 3
check "three runs got A, B and C" [ "$(sort "$T/got" | paste -sd, -)" = "A,B,C" ]
check "..C's lock is .c" [ -f "$T/lock.c" ]
wait
check "--exclusive holds every slot" [ "$("$ES" --exclusive -- bash -c 'echo $E2E_SLOT')" = ABC ]

echo "== E2E_SLOTS in the environment beats the config for one run"
hold 1
E2E_SLOTS=1 "$ES" --wait 1 -- true; rc=$?
check "E2E_SLOTS=1 with A held: 75" [ "$rc" = 75 ]
wait
check "nonsense in the config is the old two" bash -c "printf 'MUXTOPUS_E2E_SLOTS=lots\n' > '$MUXTOPUS_CONFIG'; [ \"\$('$ES' --exclusive -- bash -c 'echo \$E2E_SLOT')\" = AB ]"

echo "== remote slots: a host that answers GET /json"
# A stand-in for pw-remote-server: any HTTP server with a /json is "up".
mkdir -p "$T/www"; echo '{"ok":true}' > "$T/www/json"
HPORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -m http.server "$HPORT" --bind 127.0.0.1 --directory "$T/www" >/dev/null 2>&1 & HEALTH_PID=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$HPORT") 2>/dev/null && break; sleep 0.1; done
DEAD=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
show='echo "$E2E_SLOT|$E2E_SLOT_REMOTE|$PW_REMOTE_WS|$NODE_OPTIONS"'
out="$("$ES" -- bash -c "$show" 2>/dev/null)"
check "a free remote slot is preferred: slot C, remote" [ "${out%%|*}" = C ]
check "..the command sees E2E_SLOT_REMOTE and PW_REMOTE_WS" [ "$(cut -d'|' -f2,3 <<<"$out")" = "127.0.0.1:$HPORT|ws://127.0.0.1:$HPORT/" ]
check "..and the shim in NODE_OPTIONS" bash -c "[[ '$(cut -d'|' -f4 <<<"$out")' == *'--require \"$REPO/lib/pw-remote-shim.cjs\"'* ]]"
check "..its lock is .remote1, not a letter" [ -f "$T/lock.remote1" ]
out="$(NODE_OPTIONS=--max-old-space-size=512 "$ES" -- bash -c 'echo "$NODE_OPTIONS"' 2>/dev/null)"
check "..a caller's NODE_OPTIONS is kept" bash -c "[[ '$out' == '--max-old-space-size=512 --require '* ]]"
out="$("$ES" --local -- bash -c "$show" 2>/dev/null)"
check "--local takes a local slot, no shim" [ "$out" = "A|||" ]
out="$(E2E_PREFER=local "$ES" -- bash -c "$show" 2>/dev/null)"
check "PREFER=local takes A while it is free" [ "${out%%|*}" = A ]
hold 2
out="$(E2E_PREFER=local "$ES" --wait 6 -- bash -c "$show" 2>/dev/null)"
check "..and the remote slot once A and B are held" [ "${out%%|*}" = C ]
E2E_PREFER=local "$ES" --local --wait 1 -- true; rc=$?
check "--local with A and B held: 75, never the remote slot" [ "$rc" = 75 ]
unhold
check "--exclusive holds the remote slot too, and is local" [ "$("$ES" --exclusive -- bash -c 'echo "$E2E_SLOT|$E2E_SLOT_REMOTE"')" = "ABC|" ]
check "E2E_REMOTE= turns them off for one run" [ "$(E2E_REMOTE= "$ES" --exclusive -- bash -c 'echo $E2E_SLOT')" = AB ]
check "the same host twice is two slots" [ "$(E2E_REMOTE="127.0.0.1:$HPORT,127.0.0.1:$HPORT" "$ES" --exclusive -- bash -c 'echo $E2E_SLOT')" = ABCD ]

echo "== remote slots: MUXTOPUS_E2E_REMOTE_GPU reaches the command as PW_REMOTE_GPU"
gshow='echo "$E2E_SLOT|${PW_REMOTE_GPU-unset}"'
check "unset: no PW_REMOTE_GPU" [ "$("$ES" -- bash -c "$gshow" 2>/dev/null)" = "C|unset" ]
check "..and a caller's stray PW_REMOTE_GPU is not passed on" [ "$(PW_REMOTE_GPU=d3d11 "$ES" -- bash -c "$gshow" 2>/dev/null)" = "C|unset" ]
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\nMUXTOPUS_E2E_REMOTE_GPU=d3d11\n' "$HPORT" > "$MUXTOPUS_CONFIG"
check "d3d11 in the config: the remote run sees PW_REMOTE_GPU=d3d11" [ "$("$ES" -- bash -c "$gshow" 2>/dev/null)" = "C|d3d11" ]
check "..a local run does not" [ "$("$ES" --local -- bash -c "$gshow" 2>/dev/null)" = "A|unset" ]
check "E2E_REMOTE_GPU=keep beats it for one run" [ "$(E2E_REMOTE_GPU=keep "$ES" -- bash -c "$gshow" 2>/dev/null)" = "C|unset" ]
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
check "E2E_REMOTE_GPU=d3d11 for one run" [ "$(E2E_REMOTE_GPU=d3d11 "$ES" -- bash -c "$gshow" 2>/dev/null)" = "C|d3d11" ]
err="$(E2E_REMOTE_GPU=metal "$ES" -- bash -c "$gshow" 2>&1)"
check "a value it does not know is said and treated as keep" bash -c 'grep -q "ignoring remote GPU setting .metal." <<<"$1" && grep -q "^C|unset$" <<<"$1"' _ "$err"

echo "== MUXTOPUS_E2E_GPU_ALL reaches a remote or pc run as PW_GPU_ALL, never a local one"
ashow='echo "$E2E_SLOT|${PW_GPU_ALL-unset}"'
check "unset: no PW_GPU_ALL" [ "$("$ES" -- bash -c "$ashow" 2>/dev/null)" = "C|unset" ]
check "E2E_GPU_ALL=on: the remote run sees it" [ "$(E2E_GPU_ALL=on "$ES" -- bash -c "$ashow" 2>/dev/null)" = "C|1" ]
check "..a local run does not" [ "$(E2E_GPU_ALL=on "$ES" --local -- bash -c "$ashow" 2>/dev/null)" = "A|unset" ]
check "..and a caller's stray PW_GPU_ALL is not passed to a local run" [ "$(PW_GPU_ALL=1 "$ES" --local -- bash -c "$ashow" 2>/dev/null)" = "A|unset" ]
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\nMUXTOPUS_E2E_GPU_ALL=on\n' "$HPORT" > "$MUXTOPUS_CONFIG"
check "on in the config: the remote run sees it" [ "$("$ES" -- bash -c "$ashow" 2>/dev/null)" = "C|1" ]
check "E2E_GPU_ALL=off beats it for one run" [ "$(E2E_GPU_ALL=off "$ES" -- bash -c "$ashow" 2>/dev/null)" = "C|unset" ]
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
err="$(E2E_GPU_ALL=maybe "$ES" -- bash -c "$ashow" 2>&1)"
check "a value it does not know is said and treated as off" bash -c 'grep -q "ignoring GPU-all setting .maybe." <<<"$1" && grep -q "^C|unset$" <<<"$1"' _ "$err"

echo "== a remote host that does not answer is skipped"
out="$(E2E_REMOTE="127.0.0.1:$DEAD" "$ES" -- bash -c "$show" 2>/dev/null)"
check "a dead host: the run takes local A" [ "$out" = "A|||" ]
out="$(E2E_REMOTE="127.0.0.1:$DEAD,127.0.0.1:$HPORT" "$ES" -- bash -c "$show" 2>/dev/null)"
check "dead first, live second: the live one (D)" [ "${out%%|*}" = D ]
err="$(E2E_REMOTE="nonsense,host:12x" "$ES" -- true 2>&1 >/dev/null)"
check "a malformed entry is said and ignored" bash -c "[ \"\$(grep -c 'ignoring remote slot' <<<'$err')\" = 2 ]"

echo "== the 4090 pause: no remote slot while the flag is in force"
RL="$T/runs.tsv"; export E2E_RUNS_FILE="$RL" E2E_PAUSE_FILE="$T/pause"; : > "$RL"
export XDG_STATE_HOME="$T/state"
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
EP="$REPO/e2e-pause"
check "status with no flag: not paused, rc 1" bash -c '! "$1" status >/dev/null' _ "$EP"
"$EP" on --for 1h >/dev/null
check "status says who and until when" bash -c '"$1" status | grep -q "^4090 paused by owner until [0-9][0-9]:[0-9][0-9]$"' _ "$EP"
check "status --json is paused:true" bash -c '"$1" status --json | grep -q "\"paused\":true"' _ "$EP"
check "status --json top-level by is the name only (no state column)" bash -c '"$1" status --json | grep -q "\"paused\":true,\"by\":\"owner\","' _ "$EP"
out="$("$ES" -- bash -c "$show" 2>/dev/null)"
check "paused: the run takes a LOCAL slot (A), not the remote one" [ "${out%%|*}" = A ] && [ -z "$(cut -d'|' -f2 <<<"$out")" ]
check "..a WARN line in the run log names the pause" bash -c 'grep -P "\tWARN\t" "$1" | grep -q "4090 paused by owner until"' _ "$RL"
"$EP" off
out="$("$ES" -- bash -c "$show" 2>/dev/null)"
check "off: the remote slot is back (C)" [ "${out%%|*}" = C ]
printf 'until=%s\nby=owner\nstop=0\n' "$(( $(date +%s) - 5 ))" > "$E2E_PAUSE_FILE"
out="$("$ES" -- bash -c "$show" 2>/dev/null)"
check "an expired pause resumes by itself (C), the file is gone" [ "${out%%|*}" = C ] && [ ! -e "$E2E_PAUSE_FILE" ]
check "..and a WARN says the pause ran out" grep -q "4090 resumed (pause ran out)" "$RL"
"$EP" on --for until-resume --by gaming >/dev/null
check "until-resume gaming: status names it" bash -c '"$1" status | grep -q "paused by gaming until the owner resumes"' _ "$EP"
"$EP" off
echo "-- who paused: a lane writes its slug, an owner shell writes owner"
check "no slug, no lane window: by=owner, and it says so" bash -c 'env -u MUXTOPUS_SLUG -u TMUX_PANE "$1" on --for 1h | grep -q "paused by owner$" && grep -q "^by=owner$" "$E2E_PAUSE_FILE"' _ "$EP"
"$EP" off
check "MUXTOPUS_SLUG=e2e-lane: by=e2e-lane, printed" bash -c 'MUXTOPUS_SLUG=e2e-lane "$1" on --for 3h | grep -q "paused by e2e-lane$" && grep -q "^by=e2e-lane$" "$E2E_PAUSE_FILE"' _ "$EP"
check "..status names the lane, not the owner" bash -c '"$1" status | grep -q "paused by e2e-lane until"' _ "$EP"
"$EP" off
check "an explicit --by beats the slug" bash -c 'MUXTOPUS_SLUG=e2e-lane "$1" on --by gaming >/dev/null && grep -q "^by=gaming$" "$E2E_PAUSE_FILE"' _ "$EP"
"$EP" off
check "a bad --by is refused" bash -c '! "$1" on --by "a b" 2>/dev/null' _ "$EP"
echo "-- status reads each pc host's flag"
mkdir -p "$T/fakebin" "$T/pchome/.local/state/muxtopus"
printf '#!/bin/bash\nHOME="%s" exec bash -c "${@: -1}"\n' "$T/pchome" > "$T/fakebin/ssh"; chmod +x "$T/fakebin/ssh"
printf '[gpubox]\nssh = lanes@192.0.2.10\n' > "$T/hosts.conf"
printf 'until=0\nby=some-lane\nstop=0\n' > "$T/pchome/.local/state/muxtopus/e2e-4090-pause"
check "local not paused, pc host paused: status names host, who, until" bash -c 'PATH="$1/fakebin:$PATH" MUXTOPUS_HOSTS="$1/hosts.conf" E2E_PC=gpubox "$2" status | grep -q "^4090 paused by some-lane until the owner resumes (on gpubox)$"' _ "$T" "$EP"
check "..and --json lists the host" bash -c 'PATH="$1/fakebin:$PATH" MUXTOPUS_HOSTS="$1/hosts.conf" E2E_PC=gpubox "$2" status --json | grep -q "\"host\":\"gpubox\",\"by\":\"some-lane\""' _ "$T" "$EP"
rm -f "$T/pchome/.local/state/muxtopus/e2e-4090-pause"
check "pc host not paused either: not paused, rc 1" bash -c '! PATH="$1/fakebin:$PATH" MUXTOPUS_HOSTS="$1/hosts.conf" E2E_PC=gpubox "$2" status >/dev/null' _ "$T" "$EP"
check "unreachable host is named, not hidden" bash -c 'PATH="$1/fakebin:$PATH" MUXTOPUS_HOSTS="$1/hosts.conf" E2E_PC=nohost "$2" status | grep -q "nohost: not reachable"; true' _ "$T" "$EP"
echo "-- a running remote run ends cleanly on stop-now; a pause alone leaves it"
"$ES" -- bash -c 'exec sleep 30' >/dev/null 2>&1 & RP=$!
sleep 1.5; "$EP" on --for 1h >/dev/null; sleep 4
check "pause alone: the running run is still going" kill -0 "$RP"
"$EP" stop; for _ in $(seq 1 10); do kill -0 "$RP" 2>/dev/null || break; sleep 1; done
check "stop-now: the run is ended" bash -c '! kill -0 "$1" 2>/dev/null' _ "$RP"
check "..and a WARN says so" grep -q "ended by the owner's stop-now" "$RL"
wait "$RP" 2>/dev/null; "$EP" off
unset E2E_PAUSE_FILE XDG_STATE_HOME

echo "== the load guard: a busy host is skipped for a minute"
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
: > "$RL"
echo '{"ok":true,"cpu_pct":95,"threads":32}' > "$T/www/json"
out="$("$ES" -- bash -c "$show" 2>/dev/null)"
check "remote CPU 95 %: the run takes a local slot (A)" [ "${out%%|*}" = A ]
check "..a WARN says the load guard skipped the host" bash -c 'grep -P "\tWARN\t" "$1" | grep -q "load guard: 127.0.0.1:.* busy (load 95 of 100"' _ "$RL"
check "E2E_LOAD_MAX=off: the same host is taken (C)" [ "$(E2E_LOAD_MAX=off "$ES" -- bash -c "$show" 2>/dev/null | cut -d'|' -f1)" = C ]
check "E2E_LOAD_MAX=0.99: 95 % is under it (C)" [ "$(E2E_LOAD_MAX=0.99 "$ES" -- bash -c "$show" 2>/dev/null | cut -d'|' -f1)" = C ]
echo '{"ok":true,"cpu_pct":20,"threads":32}' > "$T/www/json"
check "remote CPU 20 %: the remote slot (C)" [ "$("$ES" -- bash -c "$show" 2>/dev/null | cut -d'|' -f1)" = C ]
echo '{"ok":true}' > "$T/www/json"
check "a server that says nothing about load is taken (C)" [ "$("$ES" -- bash -c "$show" 2>/dev/null | cut -d'|' -f1)" = C ]

echo "== --remote-only: a busy remote slot is waited for, never a local one"
# Why: a lane that must not render here used to wrap its command in a guard
# that refused a local slot, so a busy remote slot was a refused run (rc 97)
# instead of a wait. The slot is held with flock directly, as a sibling's run
# would hold it.
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\n' "$HPORT" > "$MUXTOPUS_CONFIG"
export E2E_PAUSE_FILE="$T/no-pause"; QD="$T/lock.queue"
out="$(E2E_REMOTE= "$ES" --remote-only -- bash -c 'echo RAN' 2>"$T/err")"; rc=$?
check "no remote or pc slot configured: refused at once, rc 2, nothing run" bash -c '[ "$1" = 2 ] && [ -z "$2" ] && grep -q "no remote or pc slot is configured" "$3"' _ "$rc" "$out" "$T/err"
"$ES" --remote-only --local -- true 2>/dev/null; rc=$?
check "--remote-only with --local: rc 2" [ "$rc" = 2 ]
check "a free remote slot: taken (C), no waiting line" bash -c '[ "$("$1" --remote-only -- bash -c "echo \"\$E2E_SLOT|\$E2E_SLOT_REMOTE\"" 2>"$2")" = "C|127.0.0.1:$3" ] && ! grep -q waiting "$2"' _ "$ES" "$T/err" "$HPORT"
flock "$T/lock.remote1" sleep 4 & HP=$!; sleep 0.5
s0=$SECONDS
out="$("$ES" --remote-only -- bash -c 'echo "$E2E_SLOT|$E2E_SLOT_REMOTE"' 2>"$T/err")"; rc=$?
check "busy remote slot, A and B free: queued, then ran on C (rc 0)" bash -c '[ "$1" = 0 ] && [ "$2" = "C|127.0.0.1:$3" ]' _ "$rc" "$out" "$HPORT"
check "..after the holder let go, not before" [ $((SECONDS - s0)) -ge 2 ]
check "..one waiting line, naming the kind and the queue" bash -c '[ "$(grep -c "waiting for a remote slot (0 ahead; remote-only, never local" "$1")" = 1 ]' _ "$T/err"
check "..and its ticket is gone" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$QD"
wait "$HP"
flock "$T/lock.remote1" sleep 6 & HP=$!; sleep 0.5
out="$(E2E_REMOTE_ONLY=1 "$ES" --wait 2 -- bash -c 'echo RAN' 2>"$T/err")"; rc=$?
check "E2E_REMOTE_ONLY=1, still busy at --wait: rc 75, nothing run" bash -c '[ "$1" = 75 ] && [ -z "$2" ]' _ "$rc" "$out"
check "..with a clear reason" grep -q "no remote slot came free in 2s (0 still ahead); remote-only, so not run locally" "$T/err"
check "..and a WARN row in the run log" grep -q "WARN.*remote-only run timed out" "$RL"
check "a run that allows local is unchanged: A at once" bash -c '[ "$("$1" -- bash -c "echo \$E2E_SLOT" 2>/dev/null)" = A ]' _ "$ES"
wait "$HP"

echo "== MUXTOPUS_E2E_REMOTE_ONLY: the machine's own rule, no flag needed"
cp "$MUXTOPUS_CONFIG" "$T/config.keep"
printf 'MUXTOPUS_E2E_REMOTE_ONLY=on\n' >> "$MUXTOPUS_CONFIG"
kind='echo "$E2E_SLOT|${E2E_SLOT_REMOTE:+remote}"'
check "a plain run takes the remote slot even with local preferred" bash -c '[ "$(E2E_PREFER=local "$1" -- bash -c "$2" 2>/dev/null)" = "C|remote" ]' _ "$ES" "$kind"
E2E_REMOTE= "$ES" -- true 2>/dev/null; rc=$?
check "no remote or pc slot: rc 2, not run locally" [ "$rc" = 2 ]
"$ES" --local -- true 2>"$T/err"; rc=$?
check "--local is refused: rc 2, naming the setting" bash -c '[ "$1" = 2 ] && grep -q MUXTOPUS_E2E_REMOTE_ONLY "$2"' _ "$rc" "$T/err"
"$ES" --exclusive -- true 2>/dev/null; rc=$?
check "..and --exclusive" [ "$rc" = 2 ]
check "E2E_REMOTE_ONLY=0 lifts it for one run" bash -c '[ "$(E2E_REMOTE_ONLY=0 "$1" --local -- bash -c "$2" 2>/dev/null)" = "A|" ]' _ "$ES" "$kind"
check "a pc slot's far side is not held to it" bash -c '[ "$(E2E_SLOT_PC=box E2E_REMOTE_ONLY=1 "$1" --local -- bash -c "$2" 2>/dev/null)" = "A|" ]' _ "$ES" "$kind"
cp "$T/config.keep" "$MUXTOPUS_CONFIG"

echo "== the queue is fair: a re-booking sibling does not take a waiter's slot"
# Before the queue, a run that booked the moment the slot freed beat a
# waiter asleep between polls, every time.
: > "$T/order"
flock "$T/lock.remote1" sleep 3 & HP=$!; sleep 0.3
"$ES" --remote-only -- bash -c 'echo "W1 $E2E_SLOT" >> "$1"; sleep 1' _ "$T/order" 2>"$T/w1.err" & W1=$!; sleep 0.5
"$ES" --remote-only -- bash -c 'echo "W2 $E2E_SLOT" >> "$1"' _ "$T/order" 2>"$T/w2.err" & W2=$!; sleep 0.5
check "a second waiter sees one ahead" grep -q "waiting for a remote slot (1 ahead" "$T/w2.err"
# The sibling: books again as soon as its last run ends, preferring remote.
( end=$((SECONDS + 5)); while [ $SECONDS -lt $end ]; do "$ES" -- bash -c 'echo "S $E2E_SLOT" >> "$1"; sleep 0.2' _ "$T/order" 2>/dev/null; done ) & SB=$!
wait "$HP" "$W1" "$W2" "$SB"
check "the first waiter ran on C before the second" [ "$(grep '^W' "$T/order" | paste -sd, -)" = "W1 C,W2 C" ]
check "..and while they waited the sibling only ever got local slots" bash -c '! awk "/^W2/{exit} /^S C/{f=1} END{exit !f}" "$1"' _ "$T/order"
check "..no ticket left behind" bash -c '[ -z "$(ls -A "$1" 2>/dev/null)" ]' _ "$QD"
mkdir -p "$QD"; printf '999999999\nnot a start time\n%s\n' "$T/lock.remote1" > "$QD/1000000000000000-999999999"
check "a dead waiter's ticket does not hold the slot: C" [ "$("$ES" -- bash -c 'echo $E2E_SLOT' 2>/dev/null)" = C ]
check "..and is cleared" [ ! -e "$QD/1000000000000000-999999999" ]
unset E2E_PAUSE_FILE

echo "== the run log: one line per run, WARN lines for a fall-back"
RL="$T/runs.tsv"; export E2E_RUNS_FILE="$RL"; : > "$RL"
printf 'MUXTOPUS_E2E_SLOTS=2\nMUXTOPUS_E2E_REMOTE=127.0.0.1:%s\nMUXTOPUS_E2E_REMOTE_GPU=d3d11\nMUXTOPUS_E2E_GPU_ALL=on\n' "$HPORT" > "$MUXTOPUS_CONFIG"
E2E_LANE=lane-x "$ES" -- bash -c 'exit 3' >/dev/null 2>&1
check "a remote run: one line, 11 fields" [ "$(wc -l < "$RL")" = 1 ] && [ "$(awk -F'\t' '{print NF}' "$RL")" = 11 ]
check "..lane, slot, kind, where, gpu, rc" [ "$(awk -F'\t' '{print $5"|"$6"|"$7"|"$8"|"$9"|"$10}' "$RL")" = "lane-x|C|remote|127.0.0.1:$HPORT|d3d11+all|3" ]
check "..command head" [ "$(cut -f11 "$RL")" = "bash -c exit 3" ]
check "..ISO start and a seconds count" bash -c 'awk -F"\t" "\$1 ~ /^20[0-9-]+T[0-9:]+Z\$/ && \$3 ~ /^[0-9]+\$/ {ok=1} END{exit !ok}" "$1"' _ "$RL"
: > "$RL"; E2E_LANE=lane-y "$ES" --local -- true >/dev/null 2>&1
check "a local run: kind local, gpu -" [ "$(awk -F'\t' '{print $6"|"$7"|"$9"|"$10}' "$RL")" = "A|local|-|0" ]
: > "$RL"; E2E_LANE=lane-z "$ES" --exclusive -- true >/dev/null 2>&1
check "--exclusive is logged too (every slot, local)" [ "$(awk -F'\t' '{print $6"|"$7}' "$RL")" = "ABC|local" ]
: > "$RL"; E2E_LANE=lane-w E2E_REMOTE="127.0.0.1:$DEAD" "$ES" -- true >/dev/null 2>&1
check "a dead remote host: a WARN for the host" grep -q $'\tWARN\t.*\tremote host 127.0.0.1:'"$DEAD"' does not answer' "$RL"
check "..a WARN that the run went local" grep -q $'\tWARN\t.*remote host skipped -> local' "$RL"
check "..and the run itself, kind local" [ "$(grep -v WARN "$RL" | cut -f7)" = local ]
# live file: present while the run goes, gone after
: > "$RL"; rm -rf "$T/e2e-live"; export E2E_RUNS_FILE="$T/runs.tsv"
E2E_LANE=lane-v E2E_REMOTE="127.0.0.1:$HPORT" "$ES" -- bash -c 'cat "$1"/e2e-live/*.tsv > "$1/seen"' _ "$T" >/dev/null 2>&1
check "while a run goes: its live line (pid, slot, kind, where, lane)" [ "$(awk -F'\t' '{print $3"|"$4"|"$5"|"$7}' "$T/seen")" = "C|remote|127.0.0.1:$HPORT|lane-v" ]
check "..removed when it ends" [ -z "$(ls "$T/e2e-live" 2>/dev/null)" ]
E2E_LANE=lane-v "$ES" --local -- bash -c 'kill -TERM $PPID; sleep 1' >/dev/null 2>&1
check "..and when the e2e-slot is killed" [ -z "$(ls "$T/e2e-live" 2>/dev/null)" ]
# rotation
: > "$RL"; rm -f "$RL.1"; head -c 3000 /dev/zero | tr '\0' x > "$RL"
E2E_RUNS_MAX=1000 "$ES" --local -- true >/dev/null 2>&1
check "past E2E_RUNS_MAX the file rotates to .1 and starts over" [ -s "$RL.1" ] && [ "$(wc -l < "$RL")" = 1 ]
check "an unwritable runs file does not fail the run" [ "$(E2E_RUNS_FILE=/proc/nope/x.tsv "$ES" --local -- bash -c 'exit 7' >/dev/null 2>&1; echo $?)" = 7 ]

echo "== wsl-host:PORT is the WSL default gateway"
: > "$RL"
out="$(E2E_WSL_GATEWAY=127.0.0.1 E2E_REMOTE="wsl-host:$HPORT" "$ES" -- bash -c "$show" 2>/dev/null)"
check "the alias becomes gateway:port (a remote slot, slot C)" bash -c '[[ "$1" == "C|127.0.0.1:$2|ws://127.0.0.1:$2/|"* ]]' _ "$out" "$HPORT"
check "..and the run log names the resolved address" [ "$(cut -f8 "$RL")" = "127.0.0.1:$HPORT" ]
: > "$RL"
err="$(E2E_WSL_GATEWAY=not-an-ip E2E_REMOTE="wsl-host:$HPORT" "$ES" -- bash -c "$show" 2>&1 >/dev/null)"
check "no gateway: said, a WARN logged, the run goes local" bash -c 'grep -q "no WSL default gateway" <<<"$1" && grep -q WARN "$2"' _ "$err" "$RL"
unset E2E_RUNS_FILE

echo
if [ "$FAILS" = 0 ]; then echo "$PASSES passed"; else echo "$FAILS FAILED, $PASSES passed"; fi
[ "$FAILS" = 0 ]
