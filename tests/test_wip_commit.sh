#!/usr/bin/env bash
# THE WORK-IN-PROGRESS COMMIT (WATCHDOG_WIP_COMMIT): before a lane is told to
# checkpoint at the hard budget band, what is in its worktree is committed as
# "wip: <slug> checkpoint" on its own branch -- and nowhere a commit could
# hurt: not on a default branch, not on a detached HEAD, not in the middle of
# a merge, not on a release/* branch, not with a clean tree, not for a window
# that is no lane, not when an untracked file that is not ignored looks like
# a secret (nothing is staged then), never pushed, and not at all with the
# switch off.
#
#   bash tests/test_wip_commit.sh
#
# COUNTERFACTUAL: against a watchdog without wip_commit (WIP_WATCHDOG=...)
# the lane's tree is still dirty after the checkpoint request.
SB_SOCKET="mxwip$$"
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
W="${WIP_WATCHDOG:-$REPO/claude-watchdog.sh}"
SC="$HOME/.code/schedules"; ST="$XDG_STATE_HOME/claude-watchdog"; HO="$HOME/.code/handovers"
mkdir -p "$ST" "$HO" "$SC"
setkey() { sed -i "/^$1=/d" "$MUXTOPUS_CONFIG"; printf '%s=%s\n' "$1" "$2" >> "$MUXTOPUS_CONFIG"; }
NOW="$(date +%s)"
usage() {
  local sr=$(( NOW + 240 * 60 )) wr=$(( NOW + 144 * 3600 ))
  printf 'at\t%s\nsession_pct\t%s\nsession_reset\t%s\nsession_reset_at\t%s\nweek_pct\t10\nweek_reset\t%s\nmodel\tFable\nmodel_pct\t0\naccount\tpersonal\n' \
    $(( NOW - $2 * 60 )) "$1" "$(date -d "@$sr" +%H:%M)" "$sr" "$(date -d "@$wr" '+%b %d, %H:%M')" > "$ST/usage.tsv"
}
pass() { "$W" --once >/dev/null 2>&1; }
G() { local d="$1"; shift; git -C "$d" -c user.name=t -c user.email=t@example.com "$@"; }
# A lane: a clone of one origin on its own branch, a p2 schedule entry in it
# (p2: told to checkpoint at 75%), an open handover. $2 = the branch, or
# "main" to stay on the default one.
ORIGIN="$SB/origin.git"
git init -q --bare -b main "$ORIGIN"
git init -q -b main "$SB/seed"; echo one > "$SB/seed/a.txt"; G "$SB/seed" add -A; G "$SB/seed" commit -q -m first
G "$SB/seed" push -q "$ORIGIN" main
repo() {  # repo SLUG BRANCH
  local d="$SB/wt-$1"
  git clone -q "$ORIGIN" "$d" 2>/dev/null
  [ "$2" = main ] || G "$d" checkout -q -b "$2"
  printf '%s' "$d"
}
entry() {  # entry SLUG CWD [handover: yes|no]
  printf 'type: work\nat: 2020-01-01 00:00\nslug: %s\ncwd: %s\npriority: p2\nstatus: pending\n---\ncarry on\n' "$1" "$2" > "$SC/$1.md"
  [ "${3:-yes}" = yes ] && printf '# %s\nnext: the step\n' "$1" > "$HO/STATUS-$1.md"
}
dirty() { echo two >> "$1/a.txt"; echo new > "$1/b.txt"; }
head_of() { git -C "$1" rev-parse HEAD; }
subj() { git -C "$1" log -1 --format=%s; }
sid_of() { awk -F'\t' -v n="$1" '$2==n{print $1}' "$ST/status.tsv"; }
told() { grep -q '^Budget checkpoint' "$ST/directives/$(sid_of "$1")" 2>/dev/null; }

tmux new-session -d -s claude -n home -x 220 -y 40 "sleep 900"
"$W" --on >/dev/null; "$W" --monitor-on >/dev/null
setkey WATCHDOG_BUDGET_LANES 30
printf '● Working… (esc to interrupt)\n❯ \n' > "$HOME/fake-screen"

echo "== WATCHDOG_WIP_COMMIT=off: the request, and no commit"
setkey WATCHDOG_WIP_COMMIT off
usage 5 1
d_off="$(repo woff lane/woff)"; dirty "$d_off"; entry woff "$d_off"; h_off="$(head_of "$d_off")"
pass; sleep 1; usage 77 0; pass
check "the lane was launched and told to checkpoint" told woff
check "..and nothing was committed" [ "$(head_of "$d_off")" = "$h_off" ] && [ -n "$(git -C "$d_off" status --porcelain)" ]
setkey WATCHDOG_WIP_COMMIT on

echo "== on (the default): committed on the lane's own branch before the request"
usage 5 1
d_ok="$(repo wlane lane/wlane)";  dirty "$d_ok";  entry wlane "$d_ok"
d_sub="$(repo wsub lane/wsub)";   dirty "$d_sub"; mkdir -p "$d_sub/pkg"; entry wsub "$d_sub/pkg"
d_main="$(repo wmain main)";      dirty "$d_main"; entry wmain "$d_main"
d_det="$(repo wdet lane/wdet)";   G "$d_det" checkout -q --detach; dirty "$d_det"; entry wdet "$d_det"
d_mrg="$(repo wmrg lane/wmrg)"
echo mine > "$d_mrg/a.txt"; G "$d_mrg" commit -q -am mine
G "$d_mrg" checkout -q -b other main; echo theirs > "$d_mrg/a.txt"; G "$d_mrg" commit -q -am theirs
G "$d_mrg" checkout -q lane/wmrg; G "$d_mrg" merge -q other >/dev/null 2>&1; entry wmrg "$d_mrg"
d_cln="$(repo wcln lane/wcln)";   entry wcln "$d_cln"
d_noh="$(repo wnoh lane/wnoh)";   dirty "$d_noh"; entry wnoh "$d_noh" no
d_plain="$SB/plain"; mkdir -p "$d_plain"; echo x > "$d_plain/x"; entry wplain "$d_plain"
# A secret-looking file nobody ignored: the fresh-worktree case (.env and
# certs/ copied in). And the same file IGNORED, which is no obstacle.
d_sec="$(repo wsec lane/wsec)";   dirty "$d_sec"; echo 'KEY=hunter2' > "$d_sec/.env.local"; mkdir -p "$d_sec/deep/certs"; echo k > "$d_sec/deep/certs/dev.crt"; entry wsec "$d_sec"
d_ign="$(repo wign lane/wign)";   echo '.env*' > "$d_ign/.gitignore"; G "$d_ign" add -A; G "$d_ign" commit -q -m ignore
dirty "$d_ign"; echo 'KEY=hunter2' > "$d_ign/.env"; entry wign "$d_ign"
d_rel="$(repo wrel release/v9)";  dirty "$d_rel"; entry wrel "$d_rel"
for s in ok sub main det mrg cln noh sec ign rel; do eval "h_$s=\$(head_of \"\$d_$s\")"; done
pass
check "all of them launched" [ "$(grep -l '^status: launched' "$SC"/w*.md | wc -l)" = 12 ]
sleep 1; usage 77 0; pass
check "the lane is told to checkpoint" told wlane
check "its work is committed: wip: <slug> checkpoint" [ "$(subj "$d_ok")" = "wip: wlane checkpoint" ]
check "..one commit on top of where it was" [ "$(git -C "$d_ok" rev-parse HEAD~1)" = "$h_ok" ]
check "..on its own branch" [ "$(git -C "$d_ok" symbolic-ref --short HEAD)" = lane/wlane ]
check "..the edit and the new file both in it, the tree clean" bash -c "git -C '$d_ok' show --stat --format= HEAD | grep -q 'a.txt' && git -C '$d_ok' show --stat --format= HEAD | grep -q 'b.txt' && [ -z \"\$(git -C '$d_ok' status --porcelain)\" ]"
check "..made by the watchdog where the box has no git identity" [ "$(git -C "$d_ok" log -1 --format=%an)" = "muxtopus watchdog" ]
check "..and NOT pushed: origin has no such branch, and its main did not move" bash -c "[ -z \"\$(git -C '$ORIGIN' branch --list 'lane/*')\" ] && [ \"\$(git -C '$ORIGIN' rev-parse main)\" = '$h_main' ]"
check "..the log says so" grep -q "wip commit for wlane (budget checkpoint): committed [0-9a-f]* on lane/wlane in $d_ok -- not pushed" "$ST/log"
check "a window in a subfolder: its worktree is committed whole" [ "$(subj "$d_sub")" = "wip: wsub checkpoint" ] && [ -z "$(git -C "$d_sub" status --porcelain)" ]
check "a default branch is never committed on" [ "$(head_of "$d_main")" = "$h_main" ] && [ -n "$(git -C "$d_main" status --porcelain)" ]
check "..and the log says why" grep -q "no wip commit for wmain (budget checkpoint): $d_main is on main, a default branch" "$ST/log"
check "..the lane is still told to checkpoint" told wmain
check "a detached HEAD is never committed on" [ "$(head_of "$d_det")" = "$h_det" ] && grep -q "no wip commit for wdet .*detached HEAD" "$ST/log"
check "a merge in progress is not concluded" [ "$(head_of "$d_mrg")" = "$h_mrg" ] && [ -f "$d_mrg/.git/MERGE_HEAD" ] && grep -q "no wip commit for wmrg .*in the middle of a MERGE" "$ST/log"
check "nothing changed: no commit, and no log line about it" bash -c "[ \"\$(git -C '$d_cln' rev-parse HEAD)\" = '$h_cln' ] && ! grep -q 'wip commit for wcln' '$ST/log'"
check "a window with no open handover is not a lane: left alone" [ "$(head_of "$d_noh")" = "$h_noh" ] && [ -n "$(git -C "$d_noh" status --porcelain)" ]
check "a folder that is no git worktree: said, nothing else" grep -q "no wip commit for wplain .*is not in a git worktree" "$ST/log"
check "an untracked .env that is not ignored: the whole commit is refused" [ "$(head_of "$d_sec")" = "$h_sec" ]
check "..NOTHING staged, not even the harmless files (no partial add)" bash -c "git -C '$d_sec' diff --cached --quiet && git -C '$d_sec' status --porcelain | grep -q '^?? b.txt'"
check "..the log names the patterns and the count" grep -q "no wip commit for wsec (budget checkpoint): 2 untracked file(s) in $d_sec that are not ignored look secret (pattern: .env\* certs/); nothing was staged" "$ST/log"
check "..and never the content" bash -c "! grep -q hunter2 '$ST/log'"
check "..the lane is still told to checkpoint" told wsec
check "an IGNORED .env is no obstacle: the commit is made" [ "$(subj "$d_ign")" = "wip: wign checkpoint" ]
check "..without the .env, which is still on disk" bash -c "! git -C '$d_ign' show --stat --format= HEAD | grep -q '\.env' && [ -f '$d_ign/.env' ]"
check "a release/* branch is never committed on" [ "$(head_of "$d_rel")" = "$h_rel" ] && grep -q "no wip commit for wrel .*is on release/v9, a release branch" "$ST/log"
n="$(git -C "$d_ok" rev-list --count HEAD)"; dirty "$d_ok"; pass
check "once per request: a later pass in the same window commits nothing more" [ "$(git -C "$d_ok" rev-list --count HEAD)" = "$n" ]

echo "== what looks secret (wip_secret_pattern)"
pat() { ( eval "$(sed -n '/^wip_secret_pattern() {/,/^}/p' "$W")"; wip_secret_pattern "$1" ); }
ok=1
for p in ".env:.env*" "app/.env.production:.env*" "certs/ca.crt:certs/" "a/certs/x/y:certs/" "srv/tls.key:*.key" "chain.PEM:*.pem" \
         "gh-token.txt:*token*" "tokens/a.json:*token*" ".npmrc:*npmrc*" "pkg/npmrc.bak:*npmrc*" "home/id_ed25519:id_*"; do
  [ "$(pat "${p%%:*}")" = "${p#*:}" ] || { ok=0; echo "    ${p%%:*} -> '$(pat "${p%%:*}")', wanted ${p#*:}"; }
done
check "each named pattern is caught, in any folder and any case" [ "$ok" = 1 ]
ok=1; for p in a.txt src/main.rs docs/environment.md keys.md certsx/a concerts/b identity.md; do pat "$p" >/dev/null && { ok=0; echo "    $p was refused"; }; done
check "an ordinary file is not" [ "$ok" = 1 ]

echo "== the config key"
check "WATCHDOG_WIP_COMMIT is a config key, on by default" grep -q '^WATCHDOG_WIP_COMMIT=on' "$REPO/profile.sh"
printf '● ready\n❯ \n' > "$HOME/fake-screen"

sb_done
