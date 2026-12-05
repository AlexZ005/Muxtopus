#!/usr/bin/env python3
"""A pending row says which lane it is waiting for and how long one like it
usually takes.

    .venv/bin/python tests/test_waiting.py

WHAT IS CHECKED. dashboard.schedules' pure helpers against schedule entries
and handovers written into a temporary folder -- `waiting for:` names exactly
the `after:` lanes with no done handover; `usually ~N min` is the MEDIAN of
the finished runs with the same template and model, shown only from three
runs up, and never for an entry that has neither a template nor a model --
and that the `s` view puts the words on the row.
"""
import os
import pathlib
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
tmp = pathlib.Path(tempfile.mkdtemp(prefix="muxwaiting-"))
os.environ["HOME"] = str(tmp)
os.environ["MUXTOPUS_HOME"] = str(tmp / ".code")
os.environ.pop("MUXTOPUS_CONFIG", None)
os.environ["XDG_CONFIG_HOME"] = str(tmp / ".config")
os.environ["XDG_STATE_HOME"] = str(tmp / ".local/state")
sys.path.insert(0, str(ROOT))

from dashboard import schedules as S  # noqa: E402

fails = 0


def ok(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        fails += 1


HO = tmp / "handovers"
(HO / "done").mkdir(parents=True)
# On a minute boundary: `launched:` is written to the minute, and a run timed
# from a clock mid-minute would be up to a minute "longer" than it was --
# which moved the median on some seconds of the clock and not on others.
NOW = float(int(time.time()) // 60 * 60)


def row(slug, status="pending", after="", template="lane", model="opus", launched_ago=None):
    launched = ""
    if launched_ago is not None:
        launched = time.strftime("%Y-%m-%d %H:%M", time.localtime(NOW - launched_ago * 60))
    return {"status": status, "after": after, "template": template, "model": model,
            "launched": launched, "resolved": slug, "bad": ""}


def finished(slug, took, **kw):
    """A lane launched `took` minutes before its done handover was written."""
    ago = 600
    f = HO / "done" / ("STATUS-%s.md" % slug)
    f.write_text("# %s\n" % slug)
    t1 = NOW - (ago - took) * 60
    os.utime(f, (t1, t1))
    return row(slug, status="launched", launched_ago=ago, **kw)


# ------------------------------------------------------------- waiting for
(HO / "done" / "STATUS-dep-done.md").write_text("# done\n")
ok(S.after_deps("a, b  c,d") == ["a", "b", "c", "d"], "after: is read comma or blank separated")
ok(S.waiting_for(row("x", after="dep-done"), HO) == [], "a dependency with a done handover is not waited for")
ok(S.waiting_for(row("x", after="dep-open, dep-done, dep-other"), HO) == ["dep-open", "dep-other"],
   "the ones without one are, in the order written")
ok(S.waiting_for(row("x", status="launched", after="dep-open", launched_ago=5), HO) == [],
   "a launched entry waits for nothing")
ok(S.row_hint(row("x", after="dep-open", template="", model=""), {}, HO) == "waiting for: dep-open",
   "the row says: waiting for: <lane>")
ok(S.row_hint(row("x", after="a b c d", template="", model=""), {}, HO) == "waiting for: a, b (+2)",
   "four of them: the first two and how many more")
ok(S.row_hint(row("x", template="", model=""), {}, HO) == "", "no after:, no history: nothing is added")

# ---------------------------------------------------------------- usually
two = [finished("r1", 30), finished("r2", 50)]
ok(S.usual_minutes(two, HO) == {}, "two finished runs: no estimate (a guess with a number on it)")
three = two + [finished("r3", 400)]
u = S.usual_minutes(three, HO)
ok(u == {("lane", "opus"): (50, 3)}, "three: the MEDIAN (50), not the mean (160) -- got %r" % (u,))
four = three + [finished("r4", 40)]
ok(S.usual_minutes(four, HO)[("lane", "opus")] == (45, 4), "an even count: the middle two averaged")
ok(abs(S.run_minutes(three[0], HO) - 30) < 1.01, "a run is launched: to the done handover's mtime")
mixed = four + [finished("s1", 10, model="haiku"), finished("s2", 10, model="haiku"),
                finished("t1", 5, template="", model=""), finished("t2", 5, template="", model=""),
                finished("t3", 5, template="", model="")]
u = S.usual_minutes(mixed, HO)
ok(("lane", "haiku") not in u, "another model is another kind of lane: its two runs give nothing")
ok(("", "") not in u, "entries with neither a template nor a model are never pooled")
ok(S.usual_minutes(four + [finished("z1", 0.2), finished("z2", 9 * 24 * 60)], HO)[("lane", "opus")] == (45, 4),
   "a run under a minute or over a week is not a run")
running = row("live", status="launched", launched_ago=12)
ok(S.usual_minutes(four + [running], HO)[("lane", "opus")] == (45, 4), "a lane still running is not counted")
u = S.usual_minutes(four, HO)
ok(S.row_hint(row("p"), u, HO) == "usually ~45 min", "a pending row like them: usually ~45 min")
ok(S.row_hint(row("p", after="dep-open"), u, HO) == "waiting for: dep-open · usually ~45 min",
   "..after what it is waiting for")
ok(S.row_hint(running, u, HO) == "usually ~45 min", "a launched lane that has not finished says it too")
ok(S.row_hint(three[0], u, HO) == "", "a finished one does not")
ok(S.row_hint(row("p", model="haiku"), u, HO) == "", "a pending row with no three runs like it: nothing")
ok(S.usual_text(89) == "usually ~89 min" and S.usual_text(130) == "usually ~2h10", "from 90 minutes it is hours")
bad = dict(row("p", after="dep-open"), bad="no --- separator line")
ok(S.row_hint(bad, u, HO) == "", "a corrupted entry gets no hint: it will never launch")

# -------------------------------------------------------- the view uses it
view = (ROOT / "dashboard/views/schedules.py").read_text()
ok("usual_minutes(rows, HANDOVERS_DIR)" in view, "the s view computes the estimates once per draw")
ok('row_hint(r, usual, HANDOVERS_DIR)' in view and '("  " + r["hint"], DIM)' in view,
   "..and puts the hint on the row, after the title")

print("all passed" if not fails else "%d FAILED" % fails)
sys.exit(1 if fails else 0)
