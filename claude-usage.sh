#!/usr/bin/env bash
# claude-usage.sh -- read the usage limits that Claude Code only shows in its
# TUI, cache them, and hand them to anything that asks: the dashboard, a shell,
# or a Claude session reasoning about its own budget.
#
#   claude-usage.sh --refresh          scrape now (spawns a throwaway session)
#   claude-usage.sh --ensure 15        scrape only if the cache is older than 15m
#   claude-usage.sh                    print the three lines from cache
#   claude-usage.sh --brief            one line, for a prompt or a status bar
#   claude-usage.sh --json             everything, machine-readable
#   claude-usage.sh --raw              the captured pane, for tuning the parser
#
#   claude-usage.sh --session-pct      42          (bare values, for scripts)
#   claude-usage.sh --session-reset    18:40
#   claude-usage.sh --session-limit    5h | none   (none: no 5-hour limit)
#   claude-usage.sh --week-pct         61
#   claude-usage.sh --week-reset       Sep 08, 09:00
#   claude-usage.sh --model-pct        55
#   claude-usage.sh --age              minutes since the last successful scrape
#
# WHY A SCRAPE. There is no other route. `claude` has no usage subcommand (the
# full list was checked), no JSON output and no file holding live limit state --
# ~/.claude/stats-cache.json is historical daily totals and goes stale. /usage
# is a TUI command, so the only way to read it is to run a session and look at
# the pane. That is brittle by construction, which is why a failed parse says so
# instead of leaving yesterday's numbers on screen dressed as today's.
#
# WHAT IT COSTS. A throwaway session is started, sent /usage, captured and
# killed. No turn is taken, so no completion tokens; the process lives ~15s and
# is gone. It is never left resident, both to keep ~450 MB off the machine and
# so the watchdog can never mistake it for work worth restarting.
set -uo pipefail

# PER ACCOUNT, because the numbers are. A session budget, a weekly budget and a
# reset time belong to one Claude account, so a shared cache would hand one
# account's reset time to the other account's windows -- the watchdog reads
# these figures to decide when to restart work, so that is not a cosmetic mix-up.
# Selected by --profile NAME, else CLAUDE_CONFIG_DIR, else the default account,
# whose cache path and probe-session name are exactly what they always were.
. "$(dirname "$(readlink -f "$0")")/profile.sh"
if [ "${1:-}" = "--profile" ]; then
  [ -n "${2:-}" ] || { echo "--profile needs a name" >&2; exit 2; }
  mux_use_profile "$2"; shift 2
fi
mux_export_config_dir
mux_tmux_env

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-watchdog$MUX_SUFFIX"
CACHE="$STATE_DIR/usage.tsv"
RAW="$STATE_DIR/usage.raw"
# Every reading is appended here, so "when did I ask and what did it say" has an
# answer after the fact -- the cache only ever holds the latest.
LOG="$STATE_DIR/usage.log"
# Touched when a limit resets EARLY; the dashboard shows a flourish and clears it.
HOORAY="$STATE_DIR/usage.hooray"
# Written when a read FAILS, holding the epoch and the reason. It exists so a
# failure is visible as a failure: the cache keeps its last good numbers, and
# the dashboard can say the read failed instead of showing them as current.
FAIL="$STATE_DIR/usage.fail"
# The watchdog skips this tmux session BY NAME, matching cc-usage and
# cc-usage-*, so a second account's probe is ignored by both watchdogs rather
# than being adopted by one of them as a session worth restarting.
PROBE_SESSION="cc-usage$MUX_SUFFIX"
CLAUDE="$HOME/.local/bin/claude"
mkdir -p "$STATE_DIR"

# Which model line to report. Default comes from settings.json ("fable[1m]" ->
# "fable") so the row is labelled with whatever this machine actually runs.
MODEL_KEY="${CLAUDE_USAGE_MODEL:-$(mux_json -r '.model // "opus"' "$MUX_CONFIG_DIR/settings.json" 2>/dev/null | sed 's/\[.*//')}"
MODEL_KEY="${MODEL_KEY:-opus}"

get() { awk -F'\t' -v k="$1" '$1==k{print $2; f=1} END{if(!f) print ""}' "$CACHE" 2>/dev/null; }

# Record a failed read WITHOUT touching the cache. A failure used to be written
# into the cache as a full row of empty fields stamped with the current time,
# which is the worst of both worlds: the dashboard showed "?%" and --ensure
# then judged that nothing to be fresh, so `u` refused to retry for twenty
# minutes. The last good reading is more honest than a blank one, as long as
# its age is visible -- so the cache is left exactly as it was.
note_fail() {
  printf '%s\t%s\n' "$(date +%s)" "$1" > "$FAIL"
  printf '%s\tREAD FAILED: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG"
  echo "$1" >&2
  return 1
}

# "10:39pm" -> "22:39". The comma in "Sep 5, 4:59pm" makes date(1) refuse the
# whole string, so it goes before the am/pm is split off. Anything unparseable
# is returned VERBATIM rather than blanked: a stamp we cannot normalise is still
# more use on screen than an empty field.
norm() {
  local s="$1" fmt="$2" out
  [ -n "$s" ] || return 0
  out="$(date -d "$(tr -d ',' <<<"$s" | sed -E 's/([ap]m)/ \1/I')" "+$fmt" 2>/dev/null)"
  printf '%s' "${out:-$s}"
}
to24()   { norm "$1" '%H:%M'; }
todate() { norm "$1" '%b %d, %H:%M'; }

# WHERE THE PROBE STARTS. Claude stops on the trust dialog in a folder the
# account has not accepted, and a probe stopped there never renders /usage --
# it burns twenty seconds and reports an empty panel. Trust is recorded PER
# ACCOUNT, so $HOME being trusted by the personal account says nothing about
# the work one. Ask this account's own state file, and fall back to any folder
# it has already accepted.
#
# READABLE, NOT MERELY ACCEPTED. Measured on a fresh box: the only folder the
# account had accepted was /root, left there by a `claude` run under sudo, and
# `[ -d /root ]` is false for the user who owns the session -- so the old test
# chose it, failed the directory check, fell back to $HOME and reported the
# trust dialog anyway. A folder this process cannot enter is not a candidate.
#
# jq IS NOT REQUIRED (mux_json). It used to be, silently: no jq meant no
# candidate at all, so a machine with a perfectly good trusted folder probed
# $HOME and stopped on the dialog.
probe_dir() {
  local j="$MUX_CONFIG_DIR/.claude.json" d="" c
  # The default account predates CLAUDE_CONFIG_DIR and keeps this file at
  # ~/.claude.json; a suffixed account keeps it inside its own config dir.
  [ -f "$j" ] || j="$HOME/.claude.json"
  if [ -f "$j" ]; then
    # $HOME first when it is accepted, then any other folder that is -- in the
    # file's own order, which is the order Claude Code wrote them.
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      [ -d "$c" ] && [ -x "$c" ] || continue
      if [ "$c" = "$HOME" ]; then d="$c"; break; fi
      [ -n "$d" ] || d="$c"
    done < <(mux_json -r '.projects // {} | to_entries | .[]
                          | select(.value.hasTrustDialogAccepted == true)
                          | .key' "$j" 2>/dev/null)
  fi
  [ -n "$d" ] || d="$HOME"
  [ -d "$d" ] || d="$HOME"
  printf '%s' "$d"
}

scrape() {
  command -v tmux >/dev/null 2>&1 || { note_fail "tmux not available"; return 1; }
  [ -x "$CLAUDE" ] || { note_fail "claude not found at $CLAUDE"; return 1; }

  local cwd; cwd="$(probe_dir)"
  mux_tmux kill-session -t "$PROBE_SESSION" 2>/dev/null
  # THE ACCOUNT GOES IN WITH -e. A new tmux session does NOT inherit the
  # environment of the process that created it -- it starts from the server's,
  # which is whichever account happened to start the server. Exporting
  # CLAUDE_CONFIG_DIR here is therefore not enough, and without this line every
  # account's probe read the SAME (usually personal) budget and wrote it into
  # its own cache, so the work dashboard showed the personal account's numbers.
  mux_tmux new-session -d -s "$PROBE_SESSION" -x 200 -y 50 -c "$cwd" \
    "${MUX_TMUX_ENV[@]}" \
    "$CLAUDE" 2>/dev/null || { note_fail "could not start probe session"; return 1; }
  [ -n "$MUX_PROFILE" ] || \
    mux_tmux set-environment -u -t "$PROBE_SESSION" CLAUDE_CONFIG_DIR 2>/dev/null

  # TWO DEAD ENDS, each named rather than waited out. Both sit on screen
  # forever, and both used to end as "no usage panel appeared" twenty seconds
  # later -- a message that says nothing about what to do.
  #
  # THE TRUST DIALOG IS NO LONGER ONE OF THEM. It is ANSWERED, exactly as
  # claude-watchdog.sh's pane_ready answers it for every window the scheduler
  # and the restore open: Down, then Enter, on 'Yes, I trust this folder'.
  # Treating it as fatal here was the odd one out, and it cost the whole
  # feature -- measured on a fresh box, every usage read for two hours ended
  # as "personal has not trusted /home/user" while the launcher was quietly
  # accepting the same dialog in the same folder all along. The probe opens
  # claude in a folder this account already works in; there is nothing for it
  # to decide that the launcher does not decide the same way.
  stuck_on() {
    case "$1" in
      login)  printf '%s is not logged in (%s)' "$MUX_LABEL" "$MUX_CONFIG_DIR" ;;
      setup)  printf '%s has never finished setup -- run claude once for it by hand' "$MUX_LABEL" ;;
    esac
  }

  local i txt="" bad="" trusted=""
  for i in $(seq 1 40); do          # up to ~20s for the TUI to be ready
    sleep 0.5
    txt="$(mux_tmux capture-pane -p -t "$PROBE_SESSION" 2>/dev/null || true)"
    bad=""
    # THE WORDING DRIFTS, so this matches every phrasing the dialog has had
    # rather than the one it had when this line was written. It said only
    # 'trust the files' and 'Do you trust', and Claude Code now asks "Quick
    # safety check: Is this a project you created or one you trust?" over a
    # 'Yes, I trust this folder' -- so the probe stopped recognising the
    # dialog, sat in front of it for its full twenty seconds, typed /usage
    # into it and pressed Enter on the highlighted 'No, exit'. claude then
    # quit, the pane went with it, and every read for two days ended as "no
    # usage panel appeared" with an EMPTY capture to look at. The watchdog's
    # own PROMPT_QUESTIONS had been updated and this had not;
    # tests/test_trust_wording.py now fails if they drift apart again --
    # and it matters MORE now that the answer is a keypress and not a report:
    # a dialog this does not recognise is one nothing ever answers.
    if [ -z "$trusted" ] && \
       grep -qiE 'trust the files|Do you trust|trust this folder|or one you trust|Quick safety check' <<<"$txt"; then
      trusted=trust
      mux_tmux send-keys -t "$PROBE_SESSION" Down 2>/dev/null; sleep 0.4
      mux_tmux send-keys -t "$PROBE_SESSION" Enter 2>/dev/null; sleep 1
      continue
    fi
    grep -qi 'Select login method\|Log in with your Claude'      <<<"$txt" && bad=login
    grep -qi "Let's get started\|looks best with your terminal"  <<<"$txt" && bad=setup
    if [ -n "$bad" ]; then
      mux_tmux kill-session -t "$PROBE_SESSION" 2>/dev/null
      note_fail "$(stuck_on "$bad")"
      return 1
    fi
    # NOT 'Welcome'. The onboarding and login screens are headed "Welcome to
    # Claude Code" as well, so that word alone called a fresh install ready and
    # the probe then typed /usage into a theme picker. These markers belong to
    # a live prompt: the mode line, the shortcut hint, the empty input's
    # placeholder. If none of them ever appears the loop simply runs its full
    # twenty seconds and tries anyway, which is the old behaviour and costs
    # only time.
    grep -q 'shift+tab to cycle\|for shortcuts\|Try "' <<<"$txt" && break
  done

  mux_tmux send-keys -t "$PROBE_SESSION" "/usage" 2>/dev/null
  sleep 1
  mux_tmux send-keys -t "$PROBE_SESSION" Enter 2>/dev/null

  local seen=""
  for i in $(seq 1 30); do          # up to ~15s for the panel to render
    sleep 0.5
    txt="$(mux_tmux capture-pane -p -S -200 -t "$PROBE_SESSION" 2>/dev/null || true)"
    # Specifically the PANEL heading. A looser test matches the startup banner
    # ("You've used 94% of your session limit"), which is on screen before
    # /usage has rendered anything, so the capture would fire far too early.
    #
    # EITHER HEADING, because the session block is not always there. Some
    # accounts no longer have a 5-hour limit at all, and their panel opens on
    # "Current week (all models)". Waiting for 'Current session' alone turned
    # that normal account state into a failed read every two minutes: MEASURED,
    # every read on one account failed for 30 hours ("no usage panel
    # appeared") while the cache went on showing a day-old 100% week to the
    # watchdog's gates. The session block, when it exists, is drawn first, so
    # this matches no earlier for an account that still has one.
    if grep -qE 'Current session|Current week \(' <<<"$txt"; then
      seen=1
      # one more beat so a half-drawn panel is not what gets parsed
      sleep 1.5
      txt="$(mux_tmux capture-pane -p -S -200 -t "$PROBE_SESSION" 2>/dev/null || true)"
      break
    fi
  done

  printf '%s\n' "$txt" > "$RAW"
  mux_tmux kill-session -t "$PROBE_SESSION" 2>/dev/null
  [ -n "$seen" ] || { note_fail "no usage panel appeared (see $RAW)"; return 1; }
  parse
}

# The panel puts each bucket over THREE lines -- a heading, a bar ending in
# "NN% used", then "Resets ...". So this is a small state machine keyed on the
# headings rather than a per-line grep; the first version looked for the
# percentage on the heading line, where it never is.
#
#     Current session
#     ██████████  94% used
#     Resets 10:39pm (Europe/Bucharest)
#     Current week (all models)      <- must be tested BEFORE the generic
#     Current week (Fable)              "Current week (" that follows it
#
# Colour codes are stripped first: capture-pane -p emits them.
#
# NO SESSION BLOCK IS A READING, NOT A GAP. Some accounts have no 5-hour limit
# any more (the owner's, from late November; other accounts still have one,
# and an account can gain it back). Their panel is the week block alone, and
# usually the line "Other limits and usage credits aren't shown for this
# sign-in." So the cache records the limit itself, judged afresh on EVERY read:
#
#     session_limit   5h     the panel has a "Current session" heading
#                     none   it has a week block and no session heading
#     other_limits    hidden the "aren't shown for this sign-in" line is there
#
# With `none` the session fields are EMPTY, never 0: 0% is a real reading of a
# 5-hour window, and every consumer treats 0 as "fresh budget, start work" and
# would then wait for a reset that does not exist.
parse() {
  local plain kv sp sr wp wr mp mn mr lim oth
  plain="$(sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' "$RAW")"

  kv="$(awk '
    /Current session/             { mode="session"; next }
    /Current week \(all models\)/ { mode="week";    next }
    /Current week \(/             { mode="model"
                                    m=$0; sub(/.*\(/,"",m); sub(/\).*/,"",m)
                                    print "model_name\t" m; next }
    mode != "" && match($0, /[0-9]+(\.[0-9]+)?% used/) {
      s=substr($0, RSTART, RLENGTH); sub(/% used/,"",s)
      print mode "_pct\t" s; next }
    mode != "" && match($0, /Resets[^(]*/) {
      s=substr($0, RSTART, RLENGTH); sub(/^Resets[ \t]*/,"",s)
      gsub(/[ \t]+$/,"",s)
      print mode "_reset\t" s; mode=""; next }
  ' <<<"$plain")"

  fld() { awk -F'\t' -v k="$1" '$1==k{print $2; exit}' <<<"$kv"; }
  sp="$(fld session_pct)";  sr="$(fld session_reset)"
  wp="$(fld week_pct)";     wr="$(fld week_reset)"
  mp="$(fld model_pct)";    mn="$(fld model_name)"
  mr="$(fld model_reset)"
  lim=""
  if grep -q 'Current session' <<<"$plain"; then lim=5h
  elif [ -n "${wp:-}" ]; then lim=none
  fi
  oth=shown
  grep -qi "limits.*aren't shown\|limits.*are not shown" <<<"$plain" && oth=hidden

  # Read the PREVIOUS reading before overwriting it: an early reset is only
  # visible as a change between two readings, and so is a limit that came or
  # went. A cache written before session_limit existed always had the block.
  local prev_pct prev_at prev_due prev_lim now
  prev_pct="$(get session_pct)"; prev_due="$(get session_reset_at)"
  prev_lim="$(get session_limit)"
  [ -z "$prev_lim" ] && [ -n "$prev_pct" ] && prev_lim=5h
  now="$(date +%s)"

  local due=""
  [ -n "${sr:-}" ] && due="$(date -d "$(tr -d ',' <<<"$sr" | sed -E 's/([ap]m)/ \1/I')" +%s 2>/dev/null)"
  # A reset time that has already passed names TOMORROW -- the same rule the
  # watchdog uses on the limit banner, and for the same reason.
  [ -n "$due" ] && [ "$due" -lt $(( now - 21600 )) ] && due=$(( due + 86400 ))

  # NOTHING PARSED -- LEAVE THE CACHE ALONE. Writing this result would stamp a
  # row of empty fields with the current time, and the dashboard would show
  # "?%" while --ensure considered it fresh enough not to retry. Checked
  # BEFORE the write, not after it, which is where it used to be.
  [ -n "${sp:-}${wp:-}${mp:-}" ] || {
    note_fail "usage panel captured but nothing parsed -- inspect $RAW"; return 1; }

  {
    printf 'at\t%s\n' "$now"
    printf 'session_pct\t%s\n'      "${sp:-}"
    printf 'session_reset\t%s\n'    "$(to24 "${sr:-}")"
    printf 'session_reset_at\t%s\n' "${due:-}"
    printf 'week_pct\t%s\n'         "${wp:-}"
    printf 'week_reset\t%s\n'       "$(todate "${wr:-}")"
    printf 'model\t%s\n'            "${mn:-$MODEL_KEY}"
    printf 'model_pct\t%s\n'        "${mp:-}"
    # Appended, not inserted: every reader looks a key up by name. The
    # watchdog's limit alert names it ("Fable week, resets Sep 22, 09:00").
    printf 'model_reset\t%s\n'      "$(todate "${mr:-}")"
    printf 'account\t%s\n'          "$MUX_LABEL"
    printf 'session_limit\t%s\n'    "$lim"
    printf 'other_limits\t%s\n'     "$oth"
  } > "$CACHE.tmp" && mv "$CACHE.tmp" "$CACHE"
  rm -f "$FAIL"

  check_early_reset "${prev_pct:-}" "${prev_due:-}" "${sp:-}" "$now"

  # The session column says `none` rather than `?%` for an account without the
  # limit, so the log never reads like a run of failed parses.
  local sess="${sp:-?}%"
  [ "$lim" = none ] && sess=none
  printf '%s\tsession=%s\tresets=%s\tweek=%s%%\tresets=%s\t%s=%s%%\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$sess" "$(to24 "${sr:-}")" \
    "${wp:-?}" "$(todate "${wr:-}")" "${mn:-$MODEL_KEY}" "${mp:-?}" >> "$LOG"
  check_limit_change "${prev_lim:-}" "$lim"
  return 0
}

# THE 5-HOUR LIMIT CAME OR WENT. Said ONCE, at the read that saw the change:
# the cache then holds the new state, so the next read compares equal. A first
# read ever (no previous state) is not a change, and neither is a read that
# could not tell (empty). It is a normal account state either way, so this is
# a note in the log and one line to the phone -- never usage.fail.
check_limit_change() {
  local was="$1" is="$2" title body
  [ -n "$was" ] && [ -n "$is" ] && [ "$was" != "$is" ] || return 0
  if [ "$is" = none ]; then
    printf '%s\tLIMIT CHANGE: %s has no 5-hour limit now (only the weekly one)\n' \
      "$(date '+%Y-%m-%d %H:%M:%S')" "$MUX_LABEL" >> "$LOG"
    title="5-hour limit gone: $MUX_LABEL"
    body="/usage no longer shows a 5-hour (session) limit for $MUX_LABEL. Only the weekly limit applies; the watchdog no longer holds or winds down work on the session budget."
  else
    printf '%s\tLIMIT CHANGE: %s has a 5-hour limit again\n' \
      "$(date '+%Y-%m-%d %H:%M:%S')" "$MUX_LABEL" >> "$LOG"
    title="5-hour limit back: $MUX_LABEL"
    body="/usage shows a 5-hour (session) limit for $MUX_LABEL again. The watchdog gates on it as before."
  fi
  [ "${MUXTOPUS_NOTIFY_LIMIT:-on}" = off ] && return 0
  "$(dirname "$(readlink -f "$0")")/claude-notify.sh" "$title" "$body" >/dev/null 2>&1 &
}

# A budget that empties BEFORE the clock said it would. Worth noticing because
# it is the one surprise in this system that is good news, and because it means
# work can start again now rather than at the hour printed on screen.
#
# Deliberately narrow: it fires only on a real collapse (was at least half
# spent, now essentially empty) that happens with real time left on the stated
# reset. A gentle drift downward is not a reset, and neither is a reading taken
# a minute after the deadline it was waiting for.
check_early_reset() {
  local prev="$1" due="$2" now_pct="$3" now="$4"
  [ -n "$prev" ] && [ -n "$due" ] && [ -n "$now_pct" ] || return 0
  case "$prev$now_pct$due" in *[!0-9.]*) return 0 ;; esac
  [ "${prev%%.*}" -ge 50 ] || return 0
  [ "${now_pct%%.*}" -le 5 ] || return 0
  [ "$now" -lt $(( due - 300 )) ] || return 0

  local mins=$(( (due - now) / 60 ))
  : > "$HOORAY"                      # the dashboard's party hat, cleared on read
  printf '%s\tEARLY RESET: session %s%% -> %s%% with %sm still on the clock\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$prev" "$now_pct" "$mins" >> "$LOG"
  "$(dirname "$(readlink -f "$0")")/claude-notify.sh" \
    "Limit reset early" \
    "Session budget went $prev% -> $now_pct% with ${mins}m still on the clock. You can start again now." \
    >/dev/null 2>&1 &
}

# Seconds since the last FAILED read, or -1 if the cache is the newer of the
# two (which is to say: nothing is currently failing).
fail_age() {
  local at cache_at
  at="$(cut -f1 "$FAIL" 2>/dev/null)"
  case "${at:-}" in ''|*[!0-9]*) printf '%s' "-1"; return 0 ;; esac
  cache_at="$(get at)"
  case "${cache_at:-}" in ''|*[!0-9]*) cache_at=0 ;; esac
  [ "$at" -le "$cache_at" ] && { printf '%s' "-1"; return 0; }
  printf '%s' $(( $(date +%s) - at ))
}

age_minutes() {
  local at; at="$(get at)"
  [ -n "$at" ] || { printf '%s' "-1"; return 0; }
  printf '%s' $(( ( $(date +%s) - at ) / 60 ))
}

cap() { printf '%s' "$(tr '[:lower:]' '[:upper:]' <<<"${1:0:1}")${1:1}"; }

show_lines() {
  local a; a="$(age_minutes)"
  if [ "$a" = "-1" ]; then
    echo "Session - no data. Run: claude-usage.sh --refresh"
    echo "Week    - no data."
    echo "$(cap "$MODEL_KEY") - no data."
    return 1
  fi
  if [ "$(get session_limit)" = none ]; then
    echo "Session - no 5-hour limit on this account."
  else
    printf 'Session - %s%% Used. Resets %s\n' "$(get session_pct)" "$(get session_reset)"
  fi
  printf 'Week - %s%% Used. Reset %s\n'     "$(get week_pct)"    "$(get week_reset)"
  printf '%s - %s%% Used. (Last refresh: %s)\n' \
    "$(cap "$(get model)")" "$(get model_pct)" "$(date -d "@$(get at)" +%H:%M)"
}

case "${1:-}" in
  --refresh)       scrape ;;
  --ensure)        a="$(age_minutes)"
                   # A FAILING READ MUST NOT BE RETRIED PER KEYPRESS. Once a
                   # failure stops poisoning the cache, the cache stays old --
                   # so every `u` on the dashboard would qualify and start
                   # another ~450 MB probe. One attempt a minute is plenty when
                   # the last one failed; --refresh is still the deliberate now.
                   f="$(fail_age)"
                   if { [ "$a" = "-1" ] || [ "$a" -ge "${2:-15}" ]; } \
                      && { [ "$f" = "-1" ] || [ "$f" -ge 60 ]; }; then
                     scrape >/dev/null 2>&1
                   fi
                   show_lines ;;
  --brief)         if [ "$(get session_limit)" = none ]; then
                     # No model part: an account without the 5-hour limit
                     # showed none, and "opus %" with nothing after it would
                     # read like a failed parse.
                     m=""; [ -n "$(get model_pct)" ] && m=" · $(get model) $(get model_pct)%"
                     printf '5-hour: no limit · week %s%% (resets %s)%s · read %sm ago\n' \
                       "$(get week_pct)" "$(get week_reset)" "$m" "$(age_minutes)"
                   else
                     printf 'session %s%% (resets %s) · week %s%% (resets %s) · %s %s%% · read %sm ago\n' \
                       "$(get session_pct)" "$(get session_reset)" \
                       "$(get week_pct)" "$(get week_reset)" \
                       "$(get model)" "$(get model_pct)" "$(age_minutes)"
                   fi ;;
  # session_limit is "5h", "none", or "" for a cache older than the field.
  --json)          mux_json -n --arg sp "$(get session_pct)" --arg sr "$(get session_reset)" \
                        --arg wp "$(get week_pct)"    --arg wr "$(get week_reset)" \
                        --arg m  "$(get model)"       --arg mp "$(get model_pct)" \
                        --arg sl "$(get session_limit)" --arg ol "$(get other_limits)" \
                        --arg age "$(age_minutes)" \
                     '{session:{pct:$sp,resets:$sr},week:{pct:$wp,resets:$wr},
                       model:{name:$m,pct:$mp},session_limit:$sl,other_limits:$ol,
                       age_minutes:($age|tonumber)}' ;;
  --raw)           cat "$RAW" 2>/dev/null ;;
  --session-pct)   get session_pct ;;
  --session-reset) get session_reset ;;
  --session-limit) get session_limit ;;
  --week-pct)      get week_pct ;;
  --week-reset)    get week_reset ;;
  --model-pct)     get model_pct ;;
  --model)         get model ;;
  --age)           age_minutes; echo ;;
  --parse)         parse ;;          # re-parse the last capture after a tweak
  -h|--help)       sed -n '2,29p' "$0" ;;
  "")              show_lines ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac
