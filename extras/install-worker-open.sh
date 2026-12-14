#!/bin/sh
# Installs the Worker folder relay: folder opens from any app reuse the
# running Worker (fileopen.lua) instead of starting a second instance.
#   ~/.local/bin/worker-open
#   ~/.local/share/applications/worker.desktop  (system file, Exec → worker-open %f,
#                                                registered for inode/directory)
# and makes Worker the default for folders. Re-run after a Worker update
# changes its .desktop file.
set -e
here=$(cd "$(dirname "$0")" && pwd)
src=/usr/share/applications/worker.desktop
[ -f "$src" ] || { echo "no $src" >&2; exit 1; }
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
install -m 755 "$here/bin/worker-open" "$HOME/.local/bin/worker-open"
dst="$HOME/.local/share/applications/worker.desktop"
sed -E "s|^Exec=worker\$|Exec=$HOME/.local/bin/worker-open %f|" "$src" > "$dst"
if grep -q '^MimeType=' "$dst"; then
    sed -i 's|^MimeType=|MimeType=inode/directory;|' "$dst"
else
    echo 'MimeType=inode/directory;' >> "$dst"
fi
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
xdg-mime default worker.desktop inode/directory
echo "installed; Worker is now the default for folders"
