#!/usr/bin/env bash
# hosts.conf's lane_env: extra environment for every lane a host launches,
# and the opt-out a brief can state.
#
#   bash tests/test_lane_env.sh
#
# The sandbox of tests/notify_sandbox.sh (-L mxnotify, a fake claude that
# records its argv and, here, the environment names listed in
# ~/fake-claude.envnames); nothing here reaches a real pane, schedule or
# hosts.conf. Run it on its own: the notify sandboxes share a socket name.
#
# WHAT IS UNDER TEST:
#   - no hosts.conf, or no lane_env: the window gets nothing extra, and
#     --check says why;
#   - [local] lane_env: the pairs reach the window, ~ and $HOME expanded
#     here, a missing *_DIR folder created empty and 700, the record a
#     restore reads, a non-folder value never printed;
#   - lane_env_optout: a brief with the phrase on a line of its own launches
#     WITHOUT it; the phrase inside a longer line is not an opt-out;
#   - a *_CONFIG_DIR that is not empty is a warning, and the launch goes on;
#   - refused pairs (reserved names, odd names, odd characters, a $ that is
#     not $HOME): ignored, logged, and --check fails on them;
#   - a handed entry's lane-env: header is applied after [local]'s (its
#     sender's setting for this host), and the same header in an entry that
#     was not handed over is ignored.
# The far side of a hand-over (the header written into the copy) is
# tests/test_pc_lanes.sh's.
set -uo pipefail
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
unset GH_CONFIG_DIR LE_PLAIN LE_FAR LE_X 2>/dev/null
W="$REPO/claude-watchdog.sh"
SC="$HOME/.code/schedules"; ST="$XDG_STATE_HOME/claude-watchdog"
HC="$HOME/.config/muxtopus/hosts.conf"
printf 'GH_CONFIG_DIR\nLE_PLAIN\nLE_FAR\nLE_X\n' > "$HOME/fake-claude.envnames"
entry() {  # entry NAME [body] [extra header lines...]
  local n="$1" body="${2:-carry on}"; shift 2 2>/dev/null || shift $#
  { printf 'type: work\nat: 2020-01-01 00:00\nslug: %s\ncwd: %s\nstatus: pending\n' "$n" "$HOME"
    [ $# -gt 0 ] && printf '%s\n' "$@"
    printf -- '---\n%s\n' "$body"; } > "$SC/$n.md"
}
printf '● ready\n❯ \n' > "$HOME/fake-screen"
tmux new-session -d -s claude -n home -x 120 -y 40 "sleep 600"
"$W" --on >/dev/null

launch() {  # launch NAME: one pass, then wait for its status and the env file
  rm -f "$HOME/fake-claude.env"
  "$W" --once >/dev/null 2>&1
  for i in $(seq 40); do grep -q '^status: launched' "$SC/$1.md" && [ -s "$HOME/fake-claude.env" ] && break; sleep 0.25; done
}
env_of() { grep -E "^$1( |=)" "$HOME/fake-claude.env" 2>/dev/null; }
mode_of() { stat -c %a "$1" 2>/dev/null; }

echo "== no hosts.conf: nothing extra"
entry le-none
launch le-none
check "launched" grep -q '^status: launched' "$SC/le-none.md"
check "GH_CONFIG_DIR is not set in the window" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR unset" ]
check "no lane env record" [ ! -e "$ST/lane-env/le-none" ]
check "no log line about it (nothing configured is nothing to say)" bash -c '! grep -q "le-none.md: .*lane env" "$1"' _ "$ST/log"
out="$("$W" --check le-none 2>&1)"
check "--check: host local" grep -q 'host .*local' <<<"$out"
check "--check: none, and why" grep -q 'lane env .*none -- no lane_env in hosts.conf \[local\]' <<<"$out"

echo "== [local] lane_env: the pairs reach the window"
cat > "$HC" <<'EOF'
[local]
lane_env = GH_CONFIG_DIR=~/.cache/lane-gh-empty   LE_PLAIN=s3cr3t-word LE_X=${HOME}/x
lane_env_optout = pushes from this host
EOF
entry le-on "read the web and report"
launch le-on
check "launched" grep -q '^status: launched' "$SC/le-on.md"
check "GH_CONFIG_DIR, ~ expanded here" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" ]
check "LE_X, \${HOME} expanded here" [ "$(env_of LE_X)" = "LE_X=$HOME/x" ]
check "LE_PLAIN as written" [ "$(env_of LE_PLAIN)" = "LE_PLAIN=s3cr3t-word" ]
check "the folder was created" [ -d "$HOME/.cache/lane-gh-empty" ]
check "..mode 700" [ "$(mode_of "$HOME/.cache/lane-gh-empty")" = 700 ]
check "..and empty" [ -z "$(ls -A "$HOME/.cache/lane-gh-empty")" ]
check "LE_X is not a folder name: nothing created" [ ! -e "$HOME/x" ]
check "the record a restore reads" grep -qx "GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" "$ST/lane-env/le-on"
check "..mode 600" [ "$(mode_of "$ST/lane-env/le-on")" = 600 ]
check "the log names the folder" grep -q "le-on.md: lane env GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" "$ST/log"
check "..and the reason" grep -q 'le-on.md: lane env .*-- \[local\] lane_env; the body has no line "pushes from this host"' "$ST/log"
check "..but never a value that is not a path" bash -c '! grep -q s3cr3t "$1"' _ "$ST/log"
check "the -e pairs went to tmux after the account's (a launch line exists)" grep -q 'le-on.md: lane env .*LE_PLAIN=(value not shown)' "$ST/log"
out="$("$W" --check le-on 2>&1)"; rc=$?
check "--check: rc 0" [ "$rc" = 0 ]
check "--check: the folder pair" grep -q "lane env .*GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" <<<"$out"
check "--check: the plain one hidden" grep -q 'LE_PLAIN=(value not shown)' <<<"$out"
check "--check: never the value" bash -c '! grep -q s3cr3t <<<"$1"' _ "$out"
check "--check: applied, and why" grep -q '(applied: \[local\] lane_env; the body has no line "pushes from this host")' <<<"$out"

echo "== the opt-out phrase on a line of its own: launched WITHOUT it"
entry le-off "$(printf 'open the PR when green\n  pushes from this host  \nthanks')"
launch le-off
check "launched" grep -q '^status: launched' "$SC/le-off.md"
check "GH_CONFIG_DIR is not set" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR unset" ]
check "..nor the others" [ "$(env_of LE_PLAIN)" = "LE_PLAIN unset" ]
check "no record" [ ! -e "$ST/lane-env/le-off" ]
check "the log says it opted out" grep -q 'le-off.md: no lane env -- opted out: the body has the line "pushes from this host"' "$ST/log"
out="$("$W" --check le-off 2>&1)"
check "--check: opted out" grep -q 'lane env .*none -- opted out: the body has the line "pushes from this host" (\[local\] lane_env_optout)' <<<"$out"

echo "== the phrase inside a longer line is not an opt-out"
entry le-quoted "lanes that do not say pushes from this host get the empty folder"
launch le-quoted
check "GH_CONFIG_DIR is set" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" ]

echo "== a relaunch of an opted-out slug clears its old record"
mkdir -p "$ST/lane-env"; printf 'GH_CONFIG_DIR=/old\n' > "$ST/lane-env/le-off2"
entry le-off2 "pushes from this host"
launch le-off2
check "the stale record is gone" [ ! -e "$ST/lane-env/le-off2" ]

echo "== a *_CONFIG_DIR that is not empty: a warning, and the launch goes on"
mkdir -p "$HOME/.cache/lane-gh-full"; : > "$HOME/.cache/lane-gh-full/hosts.yml"
sed -i 's|lane-gh-empty|lane-gh-full|' "$HC"
entry le-full
launch le-full
check "launched" grep -q '^status: launched' "$SC/le-full.md"
check "GH_CONFIG_DIR points there" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/lane-gh-full" ]
check "the log warns" grep -q "le-full.md: lane env: WARNING: GH_CONFIG_DIR=$HOME/.cache/lane-gh-full is not empty (1 entries)" "$ST/log"
check "..and the file is left alone" [ -f "$HOME/.cache/lane-gh-full/hosts.yml" ]

echo "== refused pairs: ignored, logged, and --check fails"
cat > "$HC" <<'EOF'
[local]
lane_env = CLAUDE_CONFIG_DIR=/nope 9BAD=1 NOEQ LE_X=a;b LE_PLAIN=$USER GH_CONFIG_DIR=$HOME/.cache/ok-dir
EOF
entry le-bad
launch le-bad
check "the valid pair still applies" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/ok-dir" ]
check "LE_X (a ;) not set" [ "$(env_of LE_X)" = "LE_X unset" ]
check "LE_PLAIN (\$USER) not set" [ "$(env_of LE_PLAIN)" = "LE_PLAIN unset" ]
check "log: the reserved name" grep -q 'le-bad.md: lane env: ignored CLAUDE_CONFIG_DIR: the launcher sets it itself' "$ST/log"
check "log: the odd name" grep -q 'le-bad.md: lane env: ignored "9BAD": not a variable name' "$ST/log"
check "log: no =" grep -q 'le-bad.md: lane env: ignored "NOEQ": not NAME=value' "$ST/log"
check "log: the odd character" grep -q 'le-bad.md: lane env: ignored LE_X: the value has a character outside' "$ST/log"
check "log: the other \$" grep -q 'le-bad.md: lane env: ignored LE_PLAIN: only \$HOME and \${HOME} are expanded' "$ST/log"
out="$("$W" --check le-bad 2>&1)"; rc=$?
check "--check: rc 1" [ "$rc" = 1 ]
check "--check: IGNORED lines" [ "$(grep -c 'IGNORED: ' <<<"$out")" = 5 ]

echo "== a handed entry: its lane-env: after [local]'s; not handed: ignored"
cat > "$HC" <<'EOF'
[local]
lane_env = GH_CONFIG_DIR=~/.cache/lane-gh-empty LE_X=local
EOF
entry le-handed "carry on" "handed-from: origin-host" "lane-env: LE_FAR=~/far-dir LE_X=sent"
launch le-handed
check "[local]'s pair" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" ]
check "the header's pair, expanded HERE" [ "$(env_of LE_FAR)" = "LE_FAR=$HOME/far-dir" ]
check "the header wins a name both set" [ "$(env_of LE_X)" = "LE_X=sent" ]
check "the log names the sender" grep -q "le-handed.md: lane env .*the lane-env: its sender (origin-host) set for this host" "$ST/log"
entry le-forged "carry on" "lane-env: LE_FAR=~/forged"
launch le-forged
check "a lane-env: in an entry that was not handed over is ignored" [ "$(env_of LE_FAR)" = "LE_FAR unset" ]
check "..and [local]'s still applies" [ "$(env_of GH_CONFIG_DIR)" = "GH_CONFIG_DIR=$HOME/.cache/lane-gh-empty" ]
out="$("$W" --check le-forged 2>&1)"
check "--check says the header is ignored" grep -q 'a lane-env: header is ignored in an entry that was not handed over' <<<"$out"

sb_done
