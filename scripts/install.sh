#!/bin/bash
# Puts FreeSky.app in /Applications and links the command into ~/.local/bin.
# Those two paths are all it writes; it installs nothing else.
#
# /Applications is the folder the system's file dialogs open by default, which is
# where macOS asks you to pick the app for its privacy settings. Without write
# access to it, the app goes to ~/Applications instead, which those dialogs hide.
set -euo pipefail
cd "$(dirname "$0")/.."

rebuild=1
if [ "${1:-}" = "--no-build" ]; then
  rebuild=0
fi

if [ "$rebuild" = "1" ] || [ ! -d build/FreeSky.app ]; then
  scripts/build.sh > /dev/null
fi

if [ -w /Applications ]; then destination="/Applications/FreeSky.app"; else destination="$HOME/Applications/FreeSky.app"; fi
link="$HOME/.local/bin/freesky"
mkdir -p "$(dirname "$destination")" "$HOME/.local/bin"

# Stop any running background worker cleanly before replacing the bundle.
if [ -x "$destination/Contents/MacOS/freesky" ]; then
  "$destination/Contents/MacOS/freesky" stop > /dev/null 2>&1 || true
fi

staged="${destination}.new.$$"
trap 'rm -rf "$staged"' EXIT
rm -rf "$staged"
ditto build/FreeSky.app "$staged"
rm -rf "$destination"
mv "$staged" "$destination"
ln -sfn "$destination/Contents/MacOS/freesky" "$link"

echo "Installed $destination"
echo "Command  $link"
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) echo "~/.local/bin is not on your PATH; add it, or call $link by its full path." ;;
esac
echo "Next     $link doctor"
