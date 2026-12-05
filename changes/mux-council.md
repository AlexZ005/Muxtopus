## watchdog: a lost run is retried as often as you say, with a pause

- `WATCHDOG_LOST_RUN_RETRIES` (default 2) is how many times a lane is asked to requeue one lost `mux-done run`, and `WATCHDOG_LOST_RUN_COOLDOWN` (default 30) the minutes between two asks. The defaults are what the watchdog did before; a run that dies on a cold start or a model download can now get a third ask, and `0` asks nothing and tells the parent at once.
- Every ask is logged, and `mux-done list` prints the attempts under the lost run: when, which ask of how many, which loss of the label.
- `mux-done retry <label>` requeues a lost run by hand -- the same command in the same folder, the lost count carried. It refuses a label that is running or was never lost.

## watchdog: work in progress is committed before a lane is told to checkpoint

- When the budget's hard line tells a lane to checkpoint, the watchdog first commits what is in the lane's worktree as `wip: <slug> checkpoint`, on the lane's own branch; a lane that stopped at its context cap gets the same commit once. A lane that runs out before it can answer has lost nothing.
- It never pushes, and it never commits on a default branch, a `release/*` branch, a detached HEAD or in the middle of a merge or rebase; a clean tree is left alone.
- It refuses, and stages nothing, when an untracked file that is not ignored looks like a secret (`.env*`, `certs/`, `*.key`, `*.pem`, `*token*`, `*npmrc*`, `id_*`); the log names the pattern, never the content. An ignored `.env` does not stop it. The log says what it did or why not.
- `WATCHDOG_WIP_COMMIT=off` turns it off.

## schedules: a brief declares the files it needs, and the orchestrator has an address

- A schedule entry may list `inputs:` -- paths relative to `~/.code`. Right before the launch they are tested on the machine that will run the lane (a `host:` entry's host is asked before the hand-over); if one is missing the lane is not started. The entry reads `blocked: inputs missing: ...` in the dashboard, the orchestrator is told once, and it launches on the first pass that finds them all.
- `claude-watchdog.sh --sync-inputs <entry>` copies a `host:` entry's inputs to its host when you ask. Nothing is copied on its own.
- A security or private tree (`sec-*`, `.private-sec*`, a security lane's handover) is never an input: `mux-lint schedule` fails on it, the entry is stalled, and `--sync-inputs` refuses it -- by name, inside a listed folder and through a link.
- `mux-send orchestrator <text>` types into this machine's orchestrator window, set once per machine with `MUXTOPUS_ORCHESTRATOR` (`claude:2`, or `<host>/claude:2` for an orchestrator on another machine). A lane handed to another machine no longer reaches whichever window happens to be number 2 there. The lane template tells every lane to use it.

## dashboard: a pending entry says what it is waiting for and how long one like it takes

- In the schedules view a pending entry held by `after:` reads `waiting for: <lane>` on its own row (two lanes named, more counted), not only in the line for the entry under the cursor.
- An entry that has not finished reads `usually ~40 min` when at least three finished entries with the same template and model exist: the median of their run times. Fewer than three, or an entry with neither a template nor a model, shows no figure.
