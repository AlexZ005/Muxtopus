## e2e-pause: a lane's pause names the lane; status reads every pc host

- `e2e-pause on` run by a lane now writes `by=<lane slug>` (from `MUXTOPUS_SLUG`, or the tmux window when it has a handover STATUS file) instead of `by=owner`, and prints the `by=` it used. Only a shell that is not a lane writes `owner`. `--by` accepts any slug as well as `owner` and `gaming`.
- `e2e-pause status` (and `--json`, which gains a `hosts` list) also reads the pause flag on each `MUXTOPUS_E2E_PC` host and names the host, who paused and until when; a host that does not answer is listed as not reachable.
