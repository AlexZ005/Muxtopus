## notifications: a free-disk alert for each host

- New `MUXTOPUS_NOTIFY_DISK` (off by default). When on, the watchdog on a host tells the phone once when the free space on `WATCHDOG_DISK_PATH` (default `/`) falls under `WATCHDOG_DISK_MIN_GB` (default 150), and says "cleared" once it is back over. Every host runs its own watchdog, so each one watches its own disk and names itself in the title.
- The three are ordinary settings: `muxtopus -c` lists them.
