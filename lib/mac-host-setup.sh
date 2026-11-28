#!/bin/bash
# mac-host-setup.sh -- the macOS half of a lanes host (docs/mac-host.md): a
# Mac that runs lanes for another machine, the way a pc host does
# (lib/pc-host-setup.sh is the Linux/WSL one).
#
#   bash lib/mac-host-setup.sh            on the Mac, as the account lanes run as
#   bash lib/mac-host-setup.sh --check    only report what is missing
#
# /bin/bash on purpose: this is the script that installs a newer bash, so it
# has to run under the 3.2 every Mac has. Idempotent; it changes only what it
# names: Homebrew packages, and one marked block in ~/.zshenv.
#
# WHAT AND WHY. muxtopus runs GNU userland and bash 4 (profile.sh says why it
# puts them first rather than speaking BSD too):
#   bash coreutils findutils gnu-sed grep gawk gnu-tar   the dialect every script is written in
#   flock                                                 e2e-slot and the schedule locks
#   rsync                                                 the handover sync; macOS ships openrsync,
#                                                         which lacks --from0 / --files-from=- as muxhosts uses them
#   tmux jq node                                          the session, mux_json's fast path, the lanes' own work
#
# ~/.zshenv, not ~/.zprofile: zsh is the login shell on a Mac, and zshenv is
# the one file it reads for EVERY shell -- including the non-interactive
# `ssh host cmd` the other machine sends, which gets PATH=/usr/bin:/bin
# otherwise and finds neither Homebrew nor ~/.local/bin (where Claude Code
# installs). pc-host-setup.sh puts the same line above .bashrc's interactive
# check for the same reason.
#
# Homebrew itself and the Xcode Command Line Tools need an administrator once;
# this script stops and says so rather than asking for a password nobody is
# there to type.
set -u
check=0; [ "${1:-}" = --check ] && check=1
[ "$(uname -s)" = Darwin ] || { echo "mac-host-setup: this is for macOS (on Linux: lib/pc-host-setup.sh)" >&2; exit 2; }

BREW=""
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do [ -x "$b" ] && { BREW="$b"; break; }; done
if [ -z "$BREW" ]; then
  echo "mac-host-setup: no Homebrew. An administrator installs it once (https://brew.sh), then run this again." >&2
  exit 1
fi
PFX="$("$BREW" --prefix)"

pkgs="bash coreutils findutils gnu-sed grep gawk gnu-tar flock rsync tmux jq node"
missing=""
for p in $pkgs; do
  [ -d "$PFX/opt/$p" ] || missing="$missing $p"
done
if [ -n "$missing" ]; then
  if [ "$check" = 1 ]; then echo "missing:$missing"
  else
    echo "mac-host-setup: brew install$missing"
    # shellcheck disable=SC2086
    "$BREW" install $missing || { echo "mac-host-setup: brew install failed" >&2; exit 1; }
  fi
else
  echo "mac-host-setup: packages: all present"
fi

MARK="# muxtopus mac-host PATH"
block="$MARK (lib/mac-host-setup.sh; every zsh, ssh commands too)
for _d in $PFX/opt/coreutils/libexec/gnubin $PFX/opt/findutils/libexec/gnubin $PFX/opt/gnu-sed/libexec/gnubin \\
          $PFX/opt/grep/libexec/gnubin $PFX/opt/gnu-tar/libexec/gnubin $PFX/opt/gawk/bin $PFX/opt/rsync/bin \\
          $PFX/bin $PFX/sbin \$HOME/.local/bin; do
  case \":\$PATH:\" in *\":\$_d:\"*) ;; *) [ -d \"\$_d\" ] && PATH=\"\$_d:\$PATH\" ;; esac
done; unset _d; export PATH
$MARK end"
if grep -qF "$MARK" "$HOME/.zshenv" 2>/dev/null; then
  echo "mac-host-setup: ~/.zshenv: PATH block present"
elif [ "$check" = 1 ]; then
  echo "missing: ~/.zshenv PATH block"
else
  printf '\n%s\n' "$block" >> "$HOME/.zshenv"
  echo "mac-host-setup: ~/.zshenv: PATH block added"
fi

# What an ssh command will see, from a clean environment as sshd gives it.
seen="$(env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/zsh -c 'command -v bash sed flock rsync tmux; bash -c "echo \$BASH_VERSION"' 2>&1)"
echo "mac-host-setup: an ssh command finds:"; printf '  %s\n' $seen
case "$seen" in
  *"$PFX/bin/bash"*) ;;
  *) echo "mac-host-setup: an ssh command still gets the system bash" >&2; exit 1 ;;
esac
