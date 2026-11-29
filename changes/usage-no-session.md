## usage: accounts without a 5-hour limit

- an account whose `/usage` panel has no 5-hour (session) block -- only the week, and "Other limits ... aren't shown for this sign-in" -- is read correctly instead of failing every read with "no usage panel appeared"; the old figures no longer sit in the cache going stale
- the dashboard header, the budget view, the schedules view and the phone's `/status` say `5-hour: no limit` for such an account (never `0%`), the week as before, and `other limits not shown` when the model's week is hidden
- nothing is held, wound down, waited for or called `stalled` on a session budget the account does not have: an `at: reset` entry is due at once; the week's limit and pace still hold launches
- it is judged on every read and per account, both ways: when an account loses or regains the limit, `usage.log` gets one `LIMIT CHANGE` line and the phone one message (`MUXTOPUS_NOTIFY_LIMIT`)
- `claude-usage.sh --session-limit`, `--json` (`"session_limit": "5h" | "none"`, `"other_limits"`) and `--brief` carry it; `usage.tsv` and the budget verdict gain a `session_limit` key
- accounts that still have the 5-hour limit see exactly what they saw before
