#!/usr/bin/env python3
"""What an account WITHOUT a 5-hour limit looks like on screen and on the
phone -- and that an account with one looks exactly as it did.

    .venv/bin/python tests/test_usage_view.py

claude-usage.sh writes `session_limit none` (and empty session fields) when
/usage shows the week block alone. These cases write usage.tsv into a scratch
HOME and read back the dashboard header's three rows (main.usage_rows, which
deck_status draws too), the schedules view's `at: reset` label, and the
Telegram /status budget line. Pure: no terminal, no daemon.
"""
import atexit
import os
import pathlib
import shutil
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
HOME = tempfile.mkdtemp(prefix="mux-usage-view-")
atexit.register(shutil.rmtree, HOME, ignore_errors=True)
os.environ.update(HOME=HOME, XDG_CONFIG_HOME=HOME + "/.config",
                  XDG_STATE_HOME=HOME + "/.local/state", XDG_DATA_HOME=HOME + "/.local/share")
for _k in ("MUXTOPUS_CONFIG", "MUXTOPUS_HOME", "MUXTOPUS_DIR", "CLAUDE_CONFIG_DIR", "TMUX"):
    os.environ.pop(_k, None)
for _k in [k for k in os.environ if k.startswith(("WATCHDOG_", "DASHBOARD_", "MUXTOPUS_"))]:
    os.environ.pop(_k, None)
sys.path.insert(0, str(ROOT))

from dashboard.core import WATCHDOG_DIR  # noqa: E402
from dashboard.views import main as mv  # noqa: E402
import muxtelegram  # noqa: E402

fails = 0


def ok(cond, what):
    global fails
    if cond:
        print("ok   " + what)
    else:
        fails += 1
        print("FAIL " + what)


WATCHDOG_DIR.mkdir(parents=True, exist_ok=True)
NOW = int(time.time())
SEEN = time.strftime("%H:%M", time.localtime(NOW))


def usage(**kv):
    base = {"at": str(NOW), "session_pct": "53", "session_reset": "22:39",
            "session_reset_at": str(NOW + 3 * 3600), "week_pct": "13",
            "week_reset": "Dec 05, 16:00", "model": "opus", "model_pct": "6",
            "model_reset": "Dec 05, 16:00", "account": "personal"}
    base.update(kv)
    (WATCHDOG_DIR / "usage.tsv").write_text("".join("%s\t%s\n" % i for i in base.items()))


def rows():
    return [t.plain for t in mv.usage_rows()]


def budget_line():
    text, _ = muxtelegram.status_text("")
    return next((l for l in text.splitlines() if l.startswith("budget:")), "")


print("== an account with the 5-hour limit: as before")
usage()
r = rows()
ok(r == ["Session 53% · resets 22:39", "Week 13% · resets Dec 05, 16:00",
         "Opus 6% · read " + SEEN], "the three rows, unchanged: %r" % r)
usage(session_limit="5h", other_limits="shown")
ok(rows() == r, "session_limit 5h draws the same three rows")
ok(budget_line().startswith("budget: session 53% · week 13% · resets "),
   "telegram: the line every phone knows (%s)" % budget_line())

print("== no 5-hour limit")
usage(session_pct="", session_reset="", session_reset_at="", model="opus",
      model_pct="", model_reset="", session_limit="none", other_limits="hidden")
r = rows()
ok(r[0] == "5-hour: no limit", "row 1 says so, not ?%% or 0%%: %r" % r[0])
ok(r[1] == "Week 13% · resets Dec 05, 16:00", "the week row as before")
ok(r[2] == "other limits not shown · read " + SEEN, "row 3: other limits not shown: %r" % r[2])
ok(not any("?" in x for x in r), "no ? anywhere")
ok(len(r) == 3, "still exactly three rows")
ok(budget_line().startswith("budget: 5-hour: no limit · week 13% · resets Dec 05, 16:00 (read "),
   "telegram: 5-hour: no limit (%s)" % budget_line())
usage(session_pct="", session_reset="", session_reset_at="", model="opus",
      model_pct="6", session_limit="none", other_limits="shown")
ok(rows()[2] == "Opus 6% · read " + SEEN, "a model week that IS shown is drawn as before")

print("== a failed read after a no-limit reading is still a failed read")
usage(session_pct="", session_reset="", session_reset_at="", model_pct="",
      session_limit="none", other_limits="hidden")
(WATCHDOG_DIR / "usage.fail").write_text("%d\tno usage panel appeared\n" % (NOW + 60))
r = rows()
ok(r[2].endswith("· stale"), "marked stale: %r" % r[2])
(WATCHDOG_DIR / "usage.fail").unlink()

print("%d FAILED" % fails if fails else "all passed")
sys.exit(1 if fails else 0)
