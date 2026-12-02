## watchdog: a systemd unit that keeps failing is reported

- `watch_units` in `hosts.conf` (per host, and `[local]` for this machine) names systemd user units to watch; when one has failed `WATCHDOG_REPORT_UNIT_FAILS` (4) runs in a row, the watchdog reports a `unit` line with the host, how long, the last success and the run's last error -- to the window in `WATCHDOG_REPORT_UNIT_PARENT`, or the phone.
- `--health` lists it too, and the line says when a run is under way, so a unit that was just fixed does not read as still broken.
