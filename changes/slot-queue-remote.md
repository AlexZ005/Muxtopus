## e2e-slot: `--remote-only` waits for a remote or pc slot instead of being refused

- `e2e-slot --remote-only` (or `E2E_REMOTE_ONLY=1`) takes a remote or pc slot and never a local one. With all of them busy it now queues, prints one `waiting for a pc slot (n ahead)` line, and runs when its turn comes. Before, it took a local slot, and a lane's own "no local" guard then refused the run (`LOCAL-SLOT-REFUSED`, rc 97).
- After `--wait` it exits 75 and says no remote or pc slot came free. A pc host that refuses the run (rc 76) is dropped and the run keeps its place in the queue. With no remote or pc slot configured it refuses at once (rc 2).
- The queue is first come, first served. A sibling that re-books the moment a slot frees no longer takes it from a run already waiting. Runs that allow local are unchanged, except that they take a local slot rather than a remote one that a queued remote-only run is waiting for.
- A run's remote or pc slot is free as soon as the run ends. Before, it stayed held for up to 3 seconds afterwards.
