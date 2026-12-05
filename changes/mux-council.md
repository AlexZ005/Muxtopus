## watchdog: a lost run is retried as often as you say, with a pause

- `WATCHDOG_LOST_RUN_RETRIES` (default 2) is how many times a lane is asked to requeue one lost `mux-done run`, and `WATCHDOG_LOST_RUN_COOLDOWN` (default 30) the minutes between two asks. The defaults are what the watchdog did before; a run that dies on a cold start or a model download can now get a third ask, and `0` asks nothing and tells the parent at once.
- Every ask is logged, and `mux-done list` prints the attempts under the lost run: when, which ask of how many, which loss of the label.
- `mux-done retry <label>` requeues a lost run by hand -- the same command in the same folder, the lost count carried. It refuses a label that is running or was never lost.

## watchdog: work in progress is committed before a lane is told to checkpoint

- When the budget's hard line tells a lane to checkpoint, the watchdog first commits what is in the lane's worktree as `wip: <slug> checkpoint`, on the lane's own branch; a lane that stopped at its context cap gets the same commit once. A lane that runs out before it can answer has lost nothing.
- It never pushes, and it never commits on a default branch, a detached HEAD or in the middle of a merge or rebase; a clean tree is left alone. The log says what it did or why not.
- `WATCHDOG_WIP_COMMIT=off` turns it off.
