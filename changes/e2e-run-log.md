## e2e: a run log, a WSL host alias, and CIDR for the browser server

- `e2e-slot` appends one line per run to `~/.local/state/muxtopus/e2e-runs.tsv`: when, how long, machine, lane (tmux window), slot letter, kind (`local`, `remote`, `pc`), where, GPU choice, exit code, command head. A `WARN` line says a configured remote or pc host did not answer, and that the run went local because of it. The file rotates by size.
- A remote entry `wsl-host:PORT` is the Windows host of a WSL guest, found from the guest's default gateway at each start, so a restart that changes its address no longer drops a lane off the GPU.
- `pw-remote-server --allow` takes IPv4 CIDR ranges (`172.16.0.0/12`) next to single addresses.
