#!/usr/bin/env python3
"""Enter on a row from another host opens it over ssh, in its own window.

Run it:  .venv/bin/python tests/test_remote_attach.py   (no pytest; needs rich)

Before this, Enter on a pc:%N row only said "ssh to it and tmux attach
there", which is a chore the dashboard can do. What has to hold:

- the local tmux gets a NEW WINDOW running ssh -t to the host's ssh target,
  never a select/switch on the far pane id (that id means nothing here);
- the far side attaches a GROUPED view session, so the lane's own session
  keeps its current window and nobody else's client moves;
- the window name has no ":" or ".", which tmux would read as a target;
- a second Enter goes back to the window it opened instead of a new one;
- a host without an ssh = line is named, not guessed.

subprocess.run is replaced, so no tmux and no ssh are touched.
"""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from rich.console import Console          # noqa: E402

import muxhosts                           # noqa: E402
import dashboard.views.main as mainmod    # noqa: E402
from dashboard.app import App             # noqa: E402

FAILS = 0


def check(ok, what):
    global FAILS
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        FAILS += 1


class R:
    def __init__(self, rc):
        self.returncode, self.stdout, self.stderr = rc, "", ""


calls = []
existing = set()


def fake_run(argv, **kw):
    calls.append(argv)
    if argv[:2] == ["tmux", "select-window"]:
        return R(0 if argv[3].lstrip("=") in existing else 1)
    if argv[:2] == ["tmux", "new-window"]:
        existing.add(argv[3])
        return R(0)
    return R(1)


mainmod.subprocess.run = fake_run
muxhosts.ssh_argv = lambda h: ["ssh", "-o", "BatchMode=yes", "far-" + h] if h == "pc" else None

app = App(2.0, Console(width=140, height=40, force_terminal=False))
m = mainmod.MainView(app)
m.sids = ["a", "b"]
m.panes = {"a": "pc:%991", "b": "mac:%5"}
m.windows = {"a": "20-connector.quality", "b": "lane"}

m.cursor = "a"
msg = m.open_selected()
check(msg == "", "Enter on a pc row opens without a message (got %r)" % msg)
nw = [c for c in calls if c[:2] == ["tmux", "new-window"]]
check(len(nw) == 1, "one local window was made")
name, cmd = nw[0][3], nw[0][4]
check(":" not in name and "." not in name, "its name has no tmux separators (%s)" % name)
check(cmd.startswith("ssh -o BatchMode=yes -t far-pc "), "it runs ssh -t to the host's target")
check("new-session -A -t" in cmd and "view-991" in cmd, "the far side makes a grouped view session")
check("destroy-unattached on" in cmd, "...that goes away when the ssh detaches")
check(not any(c[:2] == ["tmux", "switch-client"] for c in calls), "no local switch to the far pane id")

calls.clear()
msg = m.open_selected()
check(msg == "" and not any(c[:2] == ["tmux", "new-window"] for c in calls),
      "a second Enter returns to that window, no second one")

m.cursor = "b"
msg = m.open_selected()
check("mac" in msg and "ssh" in msg, "a host without an ssh line is named (got %r)" % msg)

print("%s: %d failed" % ("FAIL" if FAILS else "OK", FAILS))
sys.exit(1 if FAILS else 0)
