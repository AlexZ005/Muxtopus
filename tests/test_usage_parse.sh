#!/usr/bin/env bash
# claude-usage.sh's parser, on the two shapes /usage has: the session + week +
# model blocks most accounts show, and the week block ALONE that an account
# without a 5-hour limit shows (with "Other limits ... aren't shown for this
# sign-in."). The second used to be a failed read every two minutes; it is a
# reading, recorded as `session_limit none`, and a change between the two is
# logged once and sent to the phone once. Fixtures: tests/fixtures/usage/.
# The sandbox of tests/notify_sandbox.sh supplies the fake Bot API.
#   bash tests/test_usage_parse.sh
. "$(dirname "$0")/notify_sandbox.sh"
sb_init
U="$REPO/claude-usage.sh"
FX="$REPO/tests/fixtures/usage"
ST="$XDG_STATE_HOME/claude-watchdog"
printf 'BACKEND=telegram\nTELEGRAM_TOKEN=111:GOOD\nTELEGRAM_CHAT=4242\n' > "$CLAUDE_NOTIFY_CONF"
chmod 600 "$CLAUDE_NOTIFY_CONF"
mkdir -p "$ST"

val() { awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "$ST/usage.tsv"; }
has() { awk -F'\t' -v k="$1" '$1==k{f=1} END{exit !f}' "$ST/usage.tsv"; }
feed() { cp "$FX/$1" "$ST/usage.raw"; "$U" --parse >/dev/null 2>&1; }
msgs() { sb_ncalls sendMessage; }
# claude-notify.sh is started in the background; give it a moment to land.
settle() { local i; for i in $(seq 30); do [ "$(msgs)" -ge "$1" ] && return 0; sleep 0.1; done; return 0; }
changes() { grep -c 'LIMIT CHANGE' "$ST/usage.log" 2>/dev/null || true; }

echo "== the old shape: session + week + model, read as before"
feed session-week-model.raw; rc=$?
check "parses" [ "$rc" = 0 ]
check "session 53%" [ "$(val session_pct)" = 53 ]
check "session resets 22:39" [ "$(val session_reset)" = 22:39 ]
check "session_reset_at is an epoch" grep -qE '^[0-9]+$' <<<"$(val session_reset_at)"
check "week 13%" [ "$(val week_pct)" = 13 ]
check "model Opus 6%" [ "$(val model)/$(val model_pct)" = Opus/6 ]
check "session_limit 5h" [ "$(val session_limit)" = 5h ]
check "other limits shown" [ "$(val other_limits)" = shown ]
check "--brief is today's line" grep -qE '^session 53% \(resets 22:39\) · week 13% \(resets Dec 05, 16:00\) · Opus 6% · read 0m ago$' <<<"$("$U" --brief)"
check "--json carries session_limit 5h" [ "$("$U" --json | jq -r .session_limit)" = 5h ]
check "--json session pct as before" [ "$("$U" --json | jq -r .session.pct)" = 53 ]
check "the three lines as before" grep -q '^Session - 53% Used. Resets 22:39$' <<<"$("$U")"
check "a first read is not a change" [ "$(changes)" = 0 ]
sleep 0.5
check "and sends nothing" [ "$(msgs)" = 0 ]

echo "== the week block alone: a reading, session_limit none"
feed week-only.raw; rc=$?
check "parses (not a failure)" [ "$rc" = 0 ]
check "no usage.fail" [ ! -f "$ST/usage.fail" ]
check "session_limit none" [ "$(val session_limit)" = none ]
check "session_pct is EMPTY, not 0" eval 'has session_pct && [ -z "$(val session_pct)" ]'
check "session_reset empty" [ -z "$(val session_reset)" ]
check "session_reset_at empty" [ -z "$(val session_reset_at)" ]
check "week 13%" [ "$(val week_pct)" = 13 ]
check "week resets Dec 05, 16:00" [ "$(val week_reset)" = "Dec 05, 16:00" ]
check "other limits hidden" [ "$(val other_limits)" = hidden ]
check "--brief: 5-hour: no limit" grep -qE '^5-hour: no limit · week 13% \(resets Dec 05, 16:00\) · read 0m ago$' <<<"$("$U" --brief)"
check "--json session_limit none" [ "$("$U" --json | jq -r .session_limit)" = none ]
check "--json other_limits hidden" [ "$("$U" --json | jq -r .other_limits)" = hidden ]
check "--session-limit none" [ "$("$U" --session-limit)" = none ]
check "the three lines say so" grep -q '^Session - no 5-hour limit on this account.$' <<<"$("$U")"
check "the log says session=none, not ?%" grep -qP '\tsession=none\t.*week=13%' <<<"$(grep -v 'LIMIT CHANGE' "$ST/usage.log" | tail -1)"
check "the change is logged once" [ "$(changes)" = 1 ]
settle 1
check "and sent once" [ "$(msgs)" = 1 ]
check "naming the account" grep -q "5-hour limit gone: personal" <<<"$(sb_calls sendMessage | jq -r .text)"

echo "== the same shape again: nothing new"
feed week-only.raw
check "no second log line" [ "$(changes)" = 1 ]
sleep 0.5
check "no second message" [ "$(msgs)" = 1 ]

echo "== the limit comes back"
feed session-week-model.raw
check "session_limit 5h" [ "$(val session_limit)" = 5h ]
check "session 53% again" [ "$(val session_pct)" = 53 ]
check "logged" [ "$(changes)" = 2 ]
settle 2
check "sent: 5-hour limit back" grep -q "5-hour limit back: personal" <<<"$(sb_calls sendMessage | jq -r .text | tail -n 5)"

echo "== a cache from before session_limit existed counts as having the limit"
printf 'at\t%s\nsession_pct\t40\nsession_reset\t18:00\nsession_reset_at\t\nweek_pct\t10\nweek_reset\tDec 01, 09:00\nmodel\topus\nmodel_pct\t\nmodel_reset\t\naccount\tpersonal\n' \
  "$(( $(date +%s) - 600 ))" > "$ST/usage.tsv"
feed week-only.raw
check "the change is seen" [ "$(changes)" = 3 ]
settle 3

echo "== MUXTOPUS_NOTIFY_LIMIT=off: logged, not sent"
n="$(msgs)"
# A setting, as Settings writes it: profile.sh sets the default itself, so an
# environment variable would be overwritten before claude-usage.sh read it.
mkdir -p "$(dirname "$MUXTOPUS_CONFIG")"
printf 'MUXTOPUS_NOTIFY_LIMIT=off\n' >> "$MUXTOPUS_CONFIG"
feed session-week-model.raw
sed -i '/^MUXTOPUS_NOTIFY_LIMIT=/d' "$MUXTOPUS_CONFIG"
check "logged" [ "$(changes)" = 4 ]
sleep 0.8
check "not sent" [ "$(msgs)" = "$n" ]

echo "== a capture with neither shape is still a FAILED read"
before="$(val at)"
printf 'nothing to see here\n' > "$ST/usage.raw"
"$U" --parse >/dev/null 2>&1; rc=$?
check "fails" [ "$rc" != 0 ]
check "usage.fail written" [ -f "$ST/usage.fail" ]
check "the cache is left alone" [ "$(val at)" = "$before" ]
check "the log says READ FAILED" grep -q 'READ FAILED' <<<"$(tail -1 "$ST/usage.log")"

sb_done
