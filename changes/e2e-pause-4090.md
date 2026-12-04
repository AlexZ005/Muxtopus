## e2e: pause the GPU PC with one flag file (`e2e-pause`)

- New `e2e-pause on [--for 1h|3h|until-resume | --until EPOCH] [--by owner|gaming]`, `off`, `stop`, `status [--json]`. It writes one flag file, `~/.local/state/muxtopus/e2e-4090-pause` (`E2E_PAUSE_FILE` moves it): `until=<epoch, 0 = until resumed>`, `by=`, `stop=`. A tool of your own can write the same three lines.
- While the flag is in force `e2e-slot` hands out no remote slot and no pc slot; a run waits for a local slot within its `--wait`. Runs already going finish; `e2e-pause stop` (or `stop=` newer than their start) ends them cleanly with TERM.
- The pause ends by itself at `until`. Every change is a `WARN` line in `e2e-runs.tsv` (`4090 paused by owner until 21:00`, `4090 resumed`). `e2e-pause` copies the flag to each `MUXTOPUS_E2E_PC` host so `e2e-slot` there obeys it too (best effort).
