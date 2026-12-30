#!/bin/sh
# Rebuild ~/.local/lib/somewm/satty: satty + satty-remember.patch (writes the last
# tool/colour/size to $SATTY_STATE; restored by ~/.config/somewm/capture.lua).
# Usage: build.sh [version], default: the installed satty's version. No sudo.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ver=${1:-$(pacman -Q satty | sed 's/^satty //; s/-[^-]*$//')}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git clone -q --depth 1 -b "v$ver" https://github.com/Satty-org/Satty.git "$tmp/satty"
cd "$tmp/satty"
git apply "$here/satty-remember.patch"
cargo build --release --locked
install -Dm755 target/release/satty "$HOME/.local/lib/somewm/satty"
echo "installed satty $ver with satty-remember.patch"
