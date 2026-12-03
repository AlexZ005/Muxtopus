## lane-dev runs on macOS

- lane-dev runs on macOS: `start`, `stop`, `status` and the idle watcher work there as on Linux, using `lsof` for the port and perl for the server's own session where there is no `setsid`.
- A dev server started inside an `e2e-slot` run on macOS no longer keeps that slot locked after the run ends: it now closes the descriptors it inherits there too.
- On macOS a request that opens and closes between two of the watcher's polls is not seen as use; an open connection, a test run or another `lane-dev start` is.
