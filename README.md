# somewm config

A GNOME-like desktop on [somewm](https://github.com/trip-zip/somewm): the
AwesomeWM Lua API running on Wayland (wlroots). It started as a move off GNOME
Shell and tries to keep what GNOME did well (named workspaces that apps go to on
their own, run-or-raise hotkeys, a clock panel with notifications and a calendar,
a quick-settings style bar, nothing stealing your focus), plus tiling and a lot
less overhead.

![top bar](screenshots/bar.png)

Tested on Arch Linux, `somewm-git 2.1.2`, on a ThinkPad T14 with a us/ru
keyboard layout.

## What's in it

**Bar (top)**: workspaces · run prompt · VPN + public IP · clock with weather
and privacy indicators (click: notifications, calendar, weather, world clocks) ·
CPU/RAM/disk · Claude Code sessions · tray · keyboard layout · Wi-Fi · Bluetooth ·
phone (GSConnect) · removable drives · volume · battery + power profile.
**Taskbar (bottom)**: the windows of the current workspace as tabs.

Bar widgets have no background of their own: a rounded highlight appears on
hover, a stronger one while a button is held, and it stays on while the widget's
menu or panel is open (also when opened by a hotkey). Tags, taskbar tabs and tray
icons get the same highlight. Tooltips show status only, no click hints.

| Module | What it does |
|---|---|
| `rc.lua` | Main config: theme, bars, rules, keys, autostart, idle lock |
| `workspaces.lua` | 8 static workspaces, apps sent to their workspace (static map + learned per app, or pinned), the no-focus-stealing guard, link and tray-click exceptions |
| `runorraise.lua` | Run-or-raise hotkeys (a native stand-in for jumpapp, which is X11-only) |
| `authprompt.lua` | Password prompts (polkit, keyring, pinentry) open centred, focused and above everything |
| `instanceshade.lua` | Focused border: accent colour for an app's first window, lighter / darker shades for its 2nd, 3rd…; same colour on the taskbar underline |
| `barwidgets.lua` | Clock panel (notification history with a DND toggle, Privacy card, calendar, world clocks), CPU/RAM/disk, notification banners |
| `sharedetect.lua` | Privacy indicators in the clock: red screen-share, mic and camera icons while they're in use (a grey crossed mic when the mic is captured but muted). Screen sharing turns Do Not Disturb on (and off again, unless you'd set it yourself). The clock panel's Privacy card has Stop sharing, mic Mute and Show app buttons |
| `sessionhistory.lua` + `claude-history.py` | Searchable list of closed Claude Code and Codex sessions (terminal and VS Code); Enter reopens one in its folder, Ctrl+O continues a copy in the other assistant (also ⇄ in the panels). Continuing sends the whole conversation, tool output included, to the other provider |
| `claude.lua` + `claude-usage.sh` | [Claude Code](https://claude.com/claude-code) widget: session states (busy / waiting / idle), alerts, quick-ask popup (`claude -p`), jump to a session's terminal, today's token usage with a rough USD estimate at API prices |
| `chatgpt.lua` + `chatgpt-status.py` | ChatGPT plan widget through the [Codex CLI](https://github.com/openai/codex): used share of the plan limits, Codex sessions (jump / resume / rename), quick-ask popup (`codex exec`) |
| `askpopup.lua` | Quick-ask window shared by the two above |
| `weather.lua` | Open-Meteo weather in the clock and the panel |
| `vpn.lua` | NetworkManager VPN switcher + public IP and flag |
| `netwidgets.lua` | Wi-Fi and Bluetooth icons with menus (nmcli, BlueZ over D-Bus) |
| `btpair.lua`, `bt-pair.py` | Popup that scans for and pairs new Bluetooth devices |
| `volume.lua` | Volume: click to mute, scroll to change (touchpad-friendly: several scroll events per step), right-click for devices; a red crossed mic when the mic is muted and no app captures it |
| `battery.lua` + `powerprofile.lua` | Battery icon with the power profile (power-profiles-daemon / tuned-ppd); the theme accent follows the profile. Switches to Power Saver at 20% on battery and back when plugged in (toggle in the dropdown); scroll over it to change the screen brightness |
| `osd.lua` | Volume / brightness / mic popup |
| `clipboard.lua` | Clipboard history (cliphist) with a picker on Alt+F3 |
| `wallpaper.lua` | Wallpaper picker (right-click the desktop) |
| `tmuxsessions.lua` | tmux companion: a bubble when a long command ends in a tab you are not looking at (click = go to its pane), plus a list of finished commands and of sessions whose window was closed (reopen, rename, kill). Needs hooks in `tmux.conf` and a zsh precmd hook, see its header |
| `drives.lua` | Removable drives: an eject icon while one is plugged in, with a menu to mount, open, unmount (LUKS-aware) |
| `fileopen.lua` + `extras/bin/worker-open` | Opens folders in the running Worker file manager instead of a new window |
| `gsconnect.lua` + `remotedesktop.lua` + `virtual-pointer.py` | GSConnect (KDE Connect) without GNOME Shell: phone battery, actions, clipboard sync, and remote input from the phone |
| `dim.lua` | Darkens unfocused windows |
| `barfade.lua` | See-through bars that turn solid when a window touches them |
| `taskbarhide.lua` | Hides the bottom taskbar when the workspace has only one window |
| `kbfix.lua` | Binds letter keys by keycode, so hotkeys also work on the Russian layout |
| `kblayout.lua` | Remembers the keyboard layout per app |
| `escclose.lua` | Esc closes any open popup, menu or panel |
| `cursorhide.lua` | Hides the mouse pointer after 4 s without motion |
| `mousewarp.lua` | The pointer follows keyboard focus (Alt+Tab, launches, run-or-raise) and centres on pickers; never on mouse-driven focus, so fast mouse moves don't jump |
| `menufit.lua` | Keeps every menu on screen: menus open at the pointer, nudged in only when needed, and submenus open to the left / upwards at screen edges |
| `dbuswatch.lua` | Shared D-Bus subscriptions (NetworkManager, BlueZ, power profiles) |
| `ui.lua` | Shared palette and helpers: hover highlight (`ui.hover`, `ui.hover_attach`, `ui.track`), menu placement, layered icons |
| `traystyle.lua` | Tray icon spacing, desaturation and per-icon hover highlight |
| `bartext.lua`, `textutil.lua`, `keyrepeat.lua`, `kbdlight.lua` | Small helpers |
| `extras/` | Firefox link relay, Worker folder opener and xdg-desktop-portal routing, satty and slurp patches (see below) |

## Behaviour worth knowing

- **Nothing steals focus.** A window that opens or asks for attention without
  you starting it stays where it is and marks its workspace urgent (Win+U jumps
  there). The exceptions:
  - an app you just started from a hotkey, the launcher or the run prompt
  - a browser opening a link you just clicked in another app
  - an app whose tray icon you just clicked
  - apps listed in `M.follow` in `workspaces.lua` (VLC here)
- **Workspaces**: `home web ed ide media vm game etc im`. Apps go to the workspace
  in `M.static`. If you move an app by hand, that's remembered in
  `~/.cache/somewm/workspace-memory` (Win+Shift+Backspace forgets it).
  Apps in `M.pinned` always go to their workspace.
- **Link opens** (`extras/`): Slack, Electron and GTK apps open links through
  gio or a portal and never ask for activation, so Firefox would open in the
  background. `firefox-link` hands the URL to somewm, which starts Firefox with
  an activation token, so the window comes to the front and its workspace is
  shown.
- Password managers (KeePassXC, 1Password), the volume mixer and terminals float
  on top.
- **Mouse**: bar widgets open their panel or menu on left and right click alike
  (the clock opens the notifications panel either way; DND is Win+D or a
  button in the panel). The Bluetooth menu has the power switch, the paired
  devices and "Pair new device…". Keyboard layout: left / right click cycle forward / back.
- **Privacy**: while the screen is shared, notifications are held (DND). The
  red icons in the clock only show state; the controls are in the clock
  panel's Privacy card, so nothing stops by a stray click. A camera can't be
  released from outside the app that holds it, so its button jumps to that app.

## Keys

`Win` = Super. Letter keys are bound by keycode, so they work on any layout.

| Keys | Action |
|---|---|
| Win+1…8 / Win+Q / Win+E | Workspace n / left / right |
| Win+Shift+1…8 / Q / E | Move window there (and follow it) |
| Win+End, Win+Shift+End | Last workspace / move window there |
| Win+Escape | Minimize all but the focused window (toggle) |
| Win+U | Jump to the urgent window |
| Win+Up / Win+Down | Maximize / restore |
| Win+Left / Win+Right | Focus left / right |
| Win+Shift+arrows | Swap windows |
| Win+Tab / Win+Shift+Tab | Next / previous taskbar tab (minimized included) |
| Alt+Tab | Switch windows |
| Win+T | Toggle always on top |
| Win+I | Detached tmux sessions |
| Win+F, F11 | Toggle floating, fullscreen |
| Win+M | (Un)maximize |
| Alt+F4, Win+Shift+C | Close |
| Win+Return | Terminal (run-or-raise) · Win+Shift+Return: new terminal tab |
| Win+N / B / L / S / Z / P / J … | Run-or-raise: Firefox, qutebrowser, VS Code, Slack, Telegram, 1Password, Tidal … |
| Win (tap) / Alt+F2 | App launcher (`launcher.lua`, `winkey.lua`) / run prompt in the bar |
| Win+A | Claude quick ask |
| Win+Shift+A | Claude session history: search and reopen a closed session |
| Win+G | ChatGPT quick ask |
| Win+Shift+G | ChatGPT session history: search and reopen a closed Codex session |
| Win+X | Notifications + calendar (Shift+Esc while open: clear all notifications) |
| Win+D | Toggle Do Not Disturb |
| Alt+F3 | Clipboard history |
| Print / Shift+Print / Super+Print | Screenshot: screen under the mouse → clipboard / area → satty / window → satty |
| Win+Space | Switch keyboard layout |
| Fn+F1 | Mute (this T14 sends XF86WakeUp + F1 for it; a plain F1 still reaches apps) |
| Win+Shift+D | Toggle dimming of unfocused windows |
| Win+Shift+Escape | Lock screen · Win+Shift+I: pause auto-lock |
| Win+Ctrl+R | Reload the config (windows survive) |
| Win+F1 | All keys |

## Install

```sh
git clone https://github.com/flyboy14/somewm-config
mv ~/.config/somewm ~/.config/somewm.bak 2>/dev/null
ln -s "$PWD/somewm-config/somewm" ~/.config/somewm

# optional extras
somewm-config/extras/install-firefox-link.sh
cp somewm-config/extras/xdg-desktop-portal/somewm-portals.conf ~/.config/xdg-desktop-portal/
```

Screenshots work with the stock `satty` and `slurp`. Two optional patches improve
them: `extras/satty-remember` (satty keeps its last tool, colour and size) and
`extras/slurp-stacked` (Super+Print picks the topmost window). Run the `build.sh`
in each folder; it builds the installed version into `~/.local/lib/somewm`
(needs `git`, `cargo` / `meson`, Arch's `pacman`). `extras/bin/capture-update`
rebuilds them after package updates and expects the two folders in `~/aur/`.

Then select somewm at login, or reload a running session with Win+Ctrl+R.
Check the config first with `somewm --check ~/.config/somewm/rc.lua`, and for
syntax errors in the modules with `luajit -bl <file>.lua`. If a module fails to
load, somewm quietly falls back to its default config.

### Packages

Core: `somewm-git`, `lua-lgi`, `luajit`, `jq`, `curl`, `imagemagick`,
`networkmanager`, `pipewire` + `wireplumber` (`wpctl`, `pactl`),
`wl-clipboard`, `cliphist`, `grim`, `slurp`, `swayidle`,
`xdg-desktop-portal-wlr`, `xdg-desktop-portal-gtk`, `polkit-gnome`,
`power-profiles-daemon` or `tuned-ppd`, `playerctl`, `psmisc` (`fuser`, camera
indicator), `dbus` (`dbus-monitor`, screen-share detection).

Optional, per module: `flameshot` (screenshot editor), `claude-code` (Claude widget), `openai-codex` (ChatGPT widget), GSConnect (phone),
`pwvucontrol` (mixer), `tilix` (terminal), `1password`, `keepassxc`.

### Things to change for your setup

- `rc.lua`: the terminal, autostart apps and the run-or-raise app list. A few
  hotkeys call scripts in `~/scripts/` (translation, mic mute) that aren't in
  this repo.
- `workspaces.lua`: `M.static`, `M.pinned`, `M.follow`.
- `barwidgets.lua`: `cfg.world_clocks`.
- `weather.lua`: the location comes from your IP. To set it yourself, use
  `require("weather").setup { lat = .., lon = .., name = ".." }` in `rc.lua`.
- `theme`: the theme name (`gruvbox`). The base background is set right after
  `beautiful.init` in `rc.lua`.

## Notes on somewm

Some somewm behaviours this config works around (they're commented in the code):

- Widgets are laid out by Clay. Custom `:draw` / `:fit` are never called, a
  textbox uses the font of its first markup run for the whole text, and text
  wraps only at spaces.
- `io.popen` is wrapped as `timeout 3 sh -c "%q"`, so `$` and backticks get
  expanded by the outer shell.
- If a required module has a syntax error at reload, somewm falls back to
  `/etc/xdg/somewm/rc.lua` without telling you. Check `awesome.conffile` after
  a reload.
- Popups are placed by the compositor. Set `preferred_positions` instead of
  `x`/`y`.
- `awful.menu` submenus always open to the right, top-aligned, with no screen-edge
  flipping (`menufit.lua` fixes that). An `awful.menu` object never emits
  `property::visible`; its `.wibox` does.
- Widget shapes ignore `cr:translate()` (bake offsets into the path), and a
  shape clips the container's children. Every shape is re-evaluated on each bar
  relayout, so idle widgets shouldn't keep one (`ui.hover` sets it only while lit).

## License

No license is set yet.
