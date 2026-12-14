#!/bin/sh
# Installs the Firefox link relay (see README → "Link opens"):
#   ~/.local/bin/firefox-link
#   ~/.local/share/applications/firefox.desktop  (system file, Exec → firefox-link)
# Re-run after a Firefox update changes its .desktop file.
set -e
here=$(cd "$(dirname "$0")" && pwd)
src=/usr/share/applications/firefox.desktop
[ -f "$src" ] || { echo "no $src" >&2; exit 1; }
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
install -m 755 "$here/bin/firefox-link" "$HOME/.local/bin/firefox-link"
sed -E "s|^Exec=[^ ]*firefox|Exec=$HOME/.local/bin/firefox-link|" "$src" \
    > "$HOME/.local/share/applications/firefox.desktop"
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
echo "installed; restart long-running apps (Slack, ...) so they pick up the new handler"
