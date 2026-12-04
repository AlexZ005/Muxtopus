### schedules
#### schedules: three fixes to holds and `after:` chains

- A usage reading older than `WATCHDOG_USAGE_STALE` is blind for the week too: a host whose usage probe kept failing no longer holds every launch on a six-day-old week=100%. A host on the same account can set `usage = controller` in its `hosts.conf` section; the controller then pushes its reading with the status sync, and the host uses it whenever it is fresher than its own.
- `after:` follows the lane the schedule launched (or its handover), not any window with the same name. An unrelated open window named like the dependency no longer holds a chain, and `--check` warns when a pending entry's slug is an open window's name.
- A lane handed to another host is not counted as finished until its handover is done, and the hand-off copy keeps `after:`, so the host that launches checks the chain again right before it does. A hold that lifts no longer starts a whole chain at once.
