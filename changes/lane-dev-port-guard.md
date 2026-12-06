## lane-dev, e2e-slot: a port held by another folder's server is refused, not reused

- `e2e-slot --dev <dir> <port>` no longer runs the suite against whatever server already listens on the port: it asks `lane-dev start`, which reuses the server only when it serves that same folder and otherwise fails the run with one line saying the server on the port is not that folder's.
- `lane-dev start` on a port held by something it did not start now says so plainly, names the folder that server runs in when it can tell, and exits 3.
- The watchdog reports a lane that sits idle at its prompt for over an hour with a background shell still running, and any `e2e-slot` wait over an hour, instead of treating "1 shell still running" as busy.
