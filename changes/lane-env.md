## watchdog: extra environment for every lane a host launches

- `hosts.conf` takes `lane_env = NAME=value ...` and `lane_env_optout = <phrase>` per host: `[local]` for this machine's lanes, `[<host>]` for the lanes handed to that host. A brief with the phrase on a line of its own launches without them. Use it to start lanes that do not push with a code host CLI's config folder pointed at an empty one.
- A missing `*_DIR` / `*_HOME` folder is created empty (700); a `*_CONFIG_DIR` that is not empty is a warning in the log. A restored lane comes back with the environment it was launched with.
- `claude-watchdog.sh --check <entry>` now shows the entry's host and its lane env, and why (the opt-out phrase found or not).
- A host whose muxtopus cannot apply `lane_env` is not handed lanes while its section has one: the entry is held with a note to update muxtopus there.
