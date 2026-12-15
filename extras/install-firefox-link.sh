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
# "Make default" inside Firefox can register its own userapp-Firefox-*.desktop,
# which starts Firefox directly: send those through the relay too.
for f in "$HOME/.local/share/applications"/userapp-Firefox-*.desktop; do
    [ -f "$f" ] && sed -i -E "s|^Exec=[^ ]*/firefox( .*)?$|Exec=$HOME/.local/bin/firefox-link\\1|" "$f"
done
xdg-settings set default-web-browser firefox.desktop 2>/dev/null || true
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
echo "installed; restart long-running apps (Slack, ...) so they pick up the new handler"
