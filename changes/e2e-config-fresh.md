`e2e-slot` now reads the `MUXTOPUS_E2E_*` settings from the config file on every call. A lane that was launched before you changed them no longer keeps running on the old slots. The `E2E_*` names still override for one run.

On a WSL machine with a GPU host configured, `e2e-slot` now refuses a run (not `--exclusive` ones, which only get a `WARN` row) that landed on a local (software GL) slot, exit 76, with a message saying what to do and a `WARN` row in the run log. `E2E_ALLOW_LOCAL=1` allows one run.
