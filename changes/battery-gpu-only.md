## e2e-slot: a machine can be remote-only

- New setting `MUXTOPUS_E2E_REMOTE_ONLY=on`: every end-to-end run on this machine waits for a remote or pc slot, so a script that forgets `--remote-only` cannot start browsers locally. Off by default.
- `E2E_REMOTE_ONLY=1` no longer breaks a pc slot (its far side refused to run).
