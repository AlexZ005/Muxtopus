## e2e: a busy GPU PC is not handed another run (load guard)

- `e2e-slot` asks a remote or pc host how busy it is before handing it a run: a pc host's loadavg over its threads (`lib/e2e-pc.sh load`), a remote server's CPU % (`cpu_pct` and `threads` in `pw-remote-server`'s `/json`; Windows has no loadavg). Over `MUXTOPUS_E2E_LOAD_MAX` (default `0.8` of the threads, `off` or `0` = no guard; `E2E_LOAD_MAX` for one run) the host is skipped for a minute: the run takes another slot or waits, and one `WARN` line in the run log says why. A server that does not report its load is never held back.
