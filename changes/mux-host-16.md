## lanes on a Mac

- A Mac can be a lanes host, like a pc host: `hosts.conf` gets a section with `lanes =`, and entries with that `host:` open their windows there. `docs/mac-host.md` covers setup, and `lib/mac-host-setup.sh` installs what it needs.
- On macOS the watchdog runs as a launchd agent (`claude-watchdog.sh --install`), reads a `/proc` it builds itself each pass, and runs on Homebrew's bash and GNU tools, which `profile.sh` puts first.
- A host whose `HOME` is not this machine's (a Mac's `/Users/<name>`) gets entries and the handover folder with their paths rewritten to its `HOME`. A Linux host with the same `HOME` gets exactly what it got before.
- `--health` adds a line under each lane host: whether it answers, OS/arch, free memory, lanes in use, whether claude there is signed in (a one-word `claude -p`, at most once an hour, only its exit code kept), and its tool versions.
- On a Mac a lane starts through the account's zsh, so what `~/.zshenv` sets reaches it.
- Fixed: a claude still on its first-run screens was taken for ready, and the entry read `launched` with nothing pasted. It is now marked `error`, with a log line saying to run `claude` once on that machine.
- Fixed: a lane handed to another host without a `parent:` had its window and pane recorded in the wrong columns of the tree.
- `install.sh` fetches its standalone Python on macOS too.
