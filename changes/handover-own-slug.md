## handover.sh done moves only its own handover

- `handover.sh done <slug>` moves the STATUS (and answered QUESTIONS) of that exact slug and nothing else. The built-in integrate step no longer tells its window to also close its orchestrator's handover: that instruction had moved an open orchestrator handover into done/ while the orchestrator was still running. Delete `templates/integrate.md` and re-run `setup-schedules.py` to pick up the fixed text (an edited template is never overwritten).
