#!/bin/sh
# Rebuild ~/.local/lib/somewm/slurp: slurp + slurp-stacked.patch (-S: windows in
# front of the hovered one stay dimmed; used by ~/.config/somewm/capture.lua).
# Usage: build.sh [version], default: the installed slurp's version. No sudo.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ver=${1:-$(pacman -Q slurp | sed 's/^slurp //; s/-[^-]*$//')}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
git clone -q --depth 1 -b "v$ver" https://github.com/emersion/slurp.git "$tmp/slurp"
cd "$tmp/slurp"
git apply "$here/slurp-stacked.patch"
meson setup build --buildtype=release -Dman-pages=disabled
ninja -C build
install -Dm755 build/slurp "$HOME/.local/lib/somewm/slurp"
echo "installed slurp $ver with slurp-stacked.patch"
