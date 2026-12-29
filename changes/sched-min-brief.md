## schedules: a schedule with a lost brief is not started

- New setting `MUXTOPUS_SCHED_MIN_BRIEF` (off by default): a work entry whose task text is shorter than that many
  characters waits instead of opening a window with nothing to do. The reason shows in `--check`, and the entry
  starts on the first pass after the task is written. Resume entries are not affected.
