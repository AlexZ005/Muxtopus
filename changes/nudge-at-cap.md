## watchdog: a lane at its context cap is not nudged to continue

- A lane at its context cap is told to checkpoint and stop, never to continue: when its handover carries a `CHECKPOINT` line among its last few lines (a trailing note after it is fine), the stalled-lane nudge and the lost-notification nudge send "checkpoint and stop" instead of "continue your brief".
- The same holds when the `CHECKPOINT` line is in the first few lines of the handover (title or a bare top line); the word deep inside ordinary log text still does not count.
- Only the exact phrase `CHECKPOINT for relaunch` (case-sensitive) marks a lane at its cap; a note such as "no checkpoint yet" or the word in ordinary prose no longer does.
