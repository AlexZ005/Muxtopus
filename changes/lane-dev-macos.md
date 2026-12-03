## lane-dev runs on macOS

- lane-dev runs on macOS: `start`, `stop`, `status` and the idle watcher work there as on Linux, using `lsof` for the port and perl for the server's own session where there is no `setsid`.
- A dev server started inside an `e2e-slot` run on macOS no longer keeps that slot locked after the run ends: it now closes the descriptors it inherits there too.
- On macOS a request that opens and closes between two of the watcher's polls is not seen as use; an open connection, a test run or another `lane-dev start` is.

## watchdog: a lane that checkpointed at its context cap is reported, not nudged

- A lane whose handover says `CHECKPOINT for relaunch` is never typed into, not even "checkpoint and stop": its parent hears `checkpoint <slug>` once (the phone, when it has no parent), so it can be relaunched in a fresh window. Before, the stall nudge woke it and it went on in the oversized context it had stopped to leave.
- The lost-notification nudge (`WATCHDOG_DONE_NUDGE`) leaves such a lane alone too; its marker stays for the fresh window.
- Any other lane is nudged and reported exactly as before.
