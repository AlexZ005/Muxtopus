#!/usr/bin/env python3
"""muxproc -- a /proc for macOS, as files, so the watchdog reads one dialect.

    python3 muxproc.py build <dir>                  from this Mac (ps, sysctl, vm_stat, lsof)
    python3 muxproc.py build <dir> --fixture <fix>  from saved outputs: the tests, on Linux

WHY FILES AND NOT A SECOND CODE PATH. claude-watchdog.sh walks /proc at a
dozen places -- the process tree, every claude's argv, a dev server's cwd and
process group, the uptime, the memory guard's MemAvailable -- each with a
builtin `read`, so a pass costs no forks per process (its comments give the
numbers). A Mac has no /proc. Branching every one of those reads would leave
two copies of the trickiest code in the daemon, one of them run only on a
machine CI does not have. Instead this writes, once a pass, the handful of
files those reads use, in the exact Linux format, and the daemon's PROC
points at it. Linux keeps the real /proc and none of this runs.

WHAT IS WRITTEN, under <dir> (a symlink, swapped in whole: a reader never
sees half a tree):

  <pid>/stat      "pid (comm) S ppid pgrp 0 ... starttime": fields 4, 5 and
                  22 are real (the watchdog reads no others); starttime in
                  clock ticks since boot at 100 a second, as Linux counts them
  <pid>/cmdline   the argv, NUL separated, from the kernel (KERN_PROCARGS2)
                  for this user's processes; for others, ps's joined line
                  split on spaces, which is all ps can give
  <pid>/cwd       a symlink, for dev-server processes only: the watchdog
                  reads a cwd for nothing else, and lsof per process would
                  cost more than the whole pass
  uptime          "seconds 0.00"
  meminfo         MemTotal, MemAvailable, SwapTotal, SwapFree in kB

MemAvailable is free + inactive + speculative pages: what macOS can hand out
without compressing or swapping. It leaves out purgeable and file-backed
pages it could also reclaim, so the guard errs towards holding a launch -- a
low guess there costs a minute, a high one costs the machine.
"""
from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import sys
import time

HZ = 100
# The dashboard's SERVER_HINTS, and the watchdog's case patterns for them
# (mem_dev_servers, tag_servers): the only processes whose cwd is read.
DEV_HINTS = ("node_modules/.bin/vite", "vite dev", "npm run dev", "npm exec vite")


def etime_seconds(s: str) -> int:
    """ps etime: [[dd-]hh:]mm:ss."""
    days = 0
    if "-" in s:
        d, s = s.split("-", 1)
        days = int(d)
    parts = [int(p) for p in s.split(":")]
    while len(parts) < 3:
        parts.insert(0, 0)
    h, m, sec = parts[-3:]
    return days * 86400 + h * 3600 + m * 60 + sec


def parse_ps(text: str) -> list[tuple[int, int, int, int, str]]:
    """`ps -axww -o pid=,ppid=,pgid=,etime=,args=` rows: (pid, ppid, pgid, age, args).
    No comm column: macOS lets one hold spaces ("Google Chrome He"), so it
    would not split, and the watchdog never reads it -- stat's (comm) is the
    argv[0] basename instead."""
    rows = []
    for line in text.splitlines():
        f = line.split(None, 4)
        if len(f) < 4 or not f[0].isdigit():
            continue
        try:
            rows.append((int(f[0]), int(f[1]), int(f[2]), etime_seconds(f[3]), f[4] if len(f) > 4 else ""))
        except ValueError:
            continue
    return rows


def ps_command() -> list[str]:
    return ["ps", "-axww", "-o", "pid=,ppid=,pgid=,etime=,args="]


def parse_meminfo(vm_stat: str, memsize: str, swapusage: str) -> dict[str, int]:
    page = 4096
    m = re.search(r"page size of (\d+) bytes", vm_stat)
    if m:
        page = int(m.group(1))
    pages = {}
    for k, v in re.findall(r'^"?([^":]+)"?:\s+(\d+)\.', vm_stat, re.M):
        pages[k.strip()] = int(v)
    avail = sum(pages.get(k, 0) for k in ("Pages free", "Pages inactive", "Pages speculative")) * page
    out = {"MemTotal": int(memsize.strip() or 0) // 1024, "MemAvailable": avail // 1024}

    def mb(key: str) -> int:
        m = re.search(key + r"\s*=\s*([\d.]+)([KMG])", swapusage)
        if not m:
            return 0
        return int(float(m.group(1)) * {"K": 1, "M": 1024, "G": 1048576}[m.group(2)])
    out["SwapTotal"] = mb("total")
    out["SwapFree"] = mb("free")
    return out


def boottime(text: str) -> int:
    m = re.search(r"sec\s*=\s*(\d+)", text)
    return int(m.group(1)) if m else 0


def kernel_argv(pid: int, argmax: int) -> list[str] | None:
    """The real argv, from KERN_PROCARGS2: argc, the exec path, padding NULs,
    then argc NUL-terminated strings. Only this user's processes answer."""
    try:
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        mib = (ctypes.c_int * 3)(1, 49, pid)        # CTL_KERN, KERN_PROCARGS2
        buf = ctypes.create_string_buffer(argmax)
        size = ctypes.c_size_t(argmax)
        if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0:
            return None
        data = buf.raw[:size.value]
    except (OSError, AttributeError, ValueError):
        return None
    if len(data) < 4:
        return None
    argc = int.from_bytes(data[:4], sys.byteorder)
    rest = data[4:]
    i = rest.find(b"\0")
    if i < 0:
        return None
    while i < len(rest) and rest[i] == 0:
        i += 1
    argv = rest[i:].split(b"\0")[:argc]
    if len(argv) < argc:
        return None
    return [a.decode("utf-8", "replace") for a in argv]


def parse_lsof_cwd(text: str) -> dict[int, str]:
    """`lsof -a -d cwd -Fpn -p ...`: p<pid> then n<path> lines."""
    out, pid = {}, None
    for line in text.splitlines():
        if line.startswith("p") and line[1:].isdigit():
            pid = int(line[1:])
        elif line.startswith("n") and pid is not None:
            out[pid] = line[1:]
    return out


def run(cmd: list[str]) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def gather(fixture: pathlib.Path | None) -> dict:
    if fixture:
        def f(name: str) -> str:
            p = fixture / name
            return p.read_text() if p.exists() else ""
        argv = {}
        for line in f("argv.txt").splitlines():      # pid <TAB> arg <TAB> arg ...
            parts = line.split("\t")
            if parts and parts[0].isdigit():
                argv[int(parts[0])] = parts[1:]
        return {"ps": f("ps.txt"), "boot": f("boottime.txt"), "now": int(f("now.txt") or 0),
                "vm_stat": f("vm_stat.txt"), "memsize": f("memsize.txt"), "swap": f("swapusage.txt"),
                "argv": lambda pid: argv.get(pid), "cwd": lambda pids: parse_lsof_cwd(f("lsof.txt"))}
    try:
        argmax = int(run(["sysctl", "-n", "kern.argmax"]).strip() or 0) or 1048576
    except ValueError:
        argmax = 1048576

    def cwd(pids: list[int]) -> dict[int, str]:
        if not pids:
            return {}
        return parse_lsof_cwd(run(["lsof", "-a", "-d", "cwd", "-Fpn", "-p", ",".join(map(str, pids))]))
    return {"ps": run(ps_command()), "boot": run(["sysctl", "-n", "kern.boottime"]), "now": int(time.time()),
            "vm_stat": run(["vm_stat"]), "memsize": run(["sysctl", "-n", "hw.memsize"]),
            "swap": run(["sysctl", "-n", "vm.swapusage"]),
            "argv": lambda pid: kernel_argv(pid, argmax), "cwd": cwd}


def build(target: str, fixture: pathlib.Path | None = None) -> int:
    g = gather(fixture)
    rows = parse_ps(g["ps"])
    if not rows:
        print("muxproc: ps gave no processes", file=sys.stderr)
        return 1
    boot = boottime(g["boot"])
    up = max(0, g["now"] - boot) if boot else 0
    link = pathlib.Path(target)
    link.parent.mkdir(parents=True, exist_ok=True)
    new = link.parent / f".{link.name}.{os.getpid()}.{time.time_ns()}"
    new.mkdir()
    dev = []
    for pid, ppid, pgid, age, args in rows:
        d = new / str(pid)
        d.mkdir()
        start = max(0, up - age) * HZ
        argv = g["argv"](pid) or args.split()
        comm = os.path.basename(argv[0] if argv else "?").replace(")", "")[:15] or "?"
        fields = ["S", str(ppid), str(pgid)] + ["0"] * 16 + [str(start)]
        (d / "stat").write_text(f"{pid} ({comm}) {' '.join(fields)}\n")
        (d / "cmdline").write_bytes(b"".join(a.encode() + b"\0" for a in argv))
        joined = " ".join(argv)
        if any(h in joined for h in DEV_HINTS):
            dev.append(pid)
    for pid, path in g["cwd"](dev).items():
        if (new / str(pid)).is_dir():
            os.symlink(path, new / str(pid) / "cwd")
    (new / "uptime").write_text(f"{up}.00 0.00\n")
    mi = parse_meminfo(g["vm_stat"], g["memsize"], g["swap"])
    (new / "meminfo").write_text("".join(f"{k}:{v:>16} kB\n" for k, v in mi.items()))
    # Swap the link, then drop the trees it no longer names (a crashed
    # build's too) -- once they are a minute old. `--health` builds one of its
    # own while the daemon may be building, and a build takes well under a
    # second, so an age keeps one builder from deleting the other's half-made
    # tree; every reader goes through the link, so an old tree has no readers.
    tmp = link.parent / f".{link.name}.link.{os.getpid()}"
    os.symlink(new.name, tmp)
    os.replace(tmp, link)
    for old in link.parent.glob(f".{link.name}.*"):
        try:
            stale = time.time() - old.lstat().st_mtime > 60
        except OSError:
            continue
        if old.name != new.name and stale and old.is_dir() and not old.is_symlink():
            shutil.rmtree(old, ignore_errors=True)
    return 0


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[0] == "build":
        fix = None
        if "--fixture" in argv:
            fix = pathlib.Path(argv[argv.index("--fixture") + 1])
        return build(argv[1], fix)
    print(__doc__.split("\n\n")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
