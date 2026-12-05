## lanes no longer stall unseen

- A window sitting at a question menu now reads `asking` after 15 minutes instead of `idle`. The orchestrator (or the lane's parent window) is told once, with the question's first line, and the phone once after an hour. Nothing is typed into a menu: `mux-send` refuses it.
- A lane that stopped at its context cap with a `resume here (rN)` line in its handover is relaunched: a `-rN` schedule entry is written and the old window closed. `relaunch: off` in an entry opts out, `WATCHDOG_RELAUNCH=off` turns it off, and after 8 times it asks you instead.
- An entry whose host takes no lanes is now refused as you write it, naming the hosts that do. `lanes = 0` under `[local]` in `hosts.conf` says this machine takes none.
- New command `mux-stuck`: one table of blocked, held, asking and stalled lanes, with the reason. Run `install.sh` once to link it.
