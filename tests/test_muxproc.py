#!/usr/bin/env python3
"""muxproc.py, the /proc a Mac lanes host reads, built here from the saved
outputs of a Mac's ps, sysctl, vm_stat and lsof (tests/fixtures/macos/), and
then read back with the watchdog's own idioms -- the stat split, mapfile on
cmdline, readlink on cwd, mem_check's awk -- so a format slip fails on Linux CI.

    python3 tests/test_muxproc.py
"""
import os
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIX = ROOT / "tests" / "fixtures" / "macos"
sys.path.insert(0, str(ROOT))
import muxproc  # noqa: E402

fails = 0


def ok(cond, what):
    global fails
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        fails += 1


def bash(script, **env):
    return subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                          env={**os.environ, **env}).stdout.strip()


# ------------------------------------------------------------ the parsers
ok(muxproc.etime_seconds("42") == 42, "etime: seconds only")
ok(muxproc.etime_seconds("09:59") == 599, "etime: mm:ss")
ok(muxproc.etime_seconds("06:46:48") == 6 * 3600 + 46 * 60 + 48, "etime: hh:mm:ss")
ok(muxproc.etime_seconds("02-03:04:05") == 2 * 86400 + 3 * 3600 + 4 * 60 + 5, "etime: dd-hh:mm:ss")
rows = muxproc.parse_ps((FIX / "ps.txt").read_text())
ok(len(rows) == 6, "ps: six processes")
ok(rows[1][4].startswith("/System/Library/CoreServices/Google Chrome Helper"), "ps: an argv with spaces stays whole")
mi = muxproc.parse_meminfo((FIX / "vm_stat.txt").read_text(), "274877906944", (FIX / "swapusage.txt").read_text())
ok(mi["MemTotal"] == 268435456, "meminfo: MemTotal from hw.memsize")
ok(mi["MemAvailable"] == (13664652 + 1424761 + 134090) * 16384 // 1024, "meminfo: free+inactive+speculative, 16 KiB pages")
ok(mi["SwapTotal"] == 2048 * 1024 and mi["SwapFree"] == 1536 * 1024, "meminfo: swap from vm.swapusage")
ok(muxproc.parse_meminfo("", "0", "")["SwapTotal"] == 0, "meminfo: nothing readable is zero, not a crash")

# ------------------------------------------------------------ the tree
tmp = pathlib.Path(tempfile.mkdtemp())
proc = tmp / "proc"
ok(muxproc.build(str(proc), FIX) == 0, "build: rc 0")
ok(proc.is_symlink(), "build: the tree is a link, swapped whole")
ok(sorted(p.name for p in proc.iterdir() if p.name.isdigit()) == sorted(["1", "412", "9001", "9002", "9003", "9100"]),
   "build: one folder per process")
up = 1700100000 - 1700000000
ok((proc / "uptime").read_text().split()[0] == f"{up}.00", "uptime: now - kern.boottime")

# The watchdog's own reads (proc_scan, proc_age, mem_dev_servers, mem_check).
P = str(proc)
out = bash(r'''
  PROC="$P"
  for d in "$PROC"/[0-9]*; do
    pid="${d#"$PROC"/}"
    read -r st < "$d/stat" || continue
    st="${st##*) }"; read -r -a f <<<"$st"; read -r _ _ pg _ <<<"$st"
    printf '%s %s %s %s\n' "$pid" "${f[1]}" "$pg" "${f[19]}"
  done | sort -n''', P=P)
lines = {ln.split()[0]: ln.split()[1:] for ln in out.splitlines()}
ok(lines.get("9003", [None])[0] == "9002", "stat: field 4 is the ppid")
ok(lines.get("9100", [None, None])[1] == "9100", "stat: field 5 is the process group")
ok(lines.get("9100", [None, None, None])[2] == str((up - 42) * 100), "stat: field 22 is the start, ticks since boot")
ok(bash(r'read -r u _ < "$P/uptime"; u="${u%%.*}"; read -r st < "$P/9100/stat"; st="${st##*) }"; set -- $st; echo $(( u - ${20} / 100 ))', P=P) == "42",
   "proc_age: the process is as old as ps said")
argv = bash(r'mapfile -d "" -t a < "$P/9003/cmdline"; printf "%s|" "${a[@]}"', P=P)
ok(argv == "claude|--model|opus|--effort|high|--permission-mode|bypassPermissions|", "cmdline: the kernel's argv, NUL separated")
ok(bash(r'mapfile -d "" -t a < "$P/9002/cmdline"; echo "${#a[@]} ${a[0]}"', P=P) == "1 -zsh", "cmdline: without a kernel argv, ps's line split")
ok(bash(r'readlink "$P/9100/cwd"', P=P) == "/Users/lanes/code/app", "cwd: a dev server's, from lsof")
ok(not (proc / "9003" / "cwd").exists(), "cwd: not read for anything else")
ok((proc / "412" / "stat").read_text().startswith("412 (Google) S 1 412 "), "stat: comm is argv[0]'s basename, so `##*) ` cuts once")
ok(bash(r'''awk '/^MemAvailable:/{a=$2} /^SwapTotal:/{t=$2} /^SwapFree:/{f=$2}
               END{if (a == "") exit 1; printf "%d %d %d\n", a, t, t-f}' "$P/meminfo"''', P=P)
   == f"{mi['MemAvailable']} {2048 * 1024} {512 * 1024}", "meminfo: mem_check's awk reads it")

# A second build swaps the link; the first tree goes once it is a minute old.
first = os.readlink(proc)
os.utime(tmp / first, (0, 0))
ok(muxproc.build(str(proc), FIX) == 0, "rebuild: rc 0")
ok(os.readlink(proc) != first, "rebuild: the link names the new tree")
ok(not (tmp / first).exists(), "rebuild: the stale tree is removed")
second = os.readlink(proc)
ok(muxproc.build(str(proc), FIX) == 0 and (tmp / second).exists(), "rebuild: a tree under a minute old is kept (another builder may be reading it)")

print("\n%s" % ("all passed" if not fails else f"{fails} FAILED"))
sys.exit(1 if fails else 0)
