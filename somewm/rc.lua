-- somewmrc.lua - Default configuration for somewm (AwesomeWM on Wayland)
--
-- Copy this file to ~/.config/somewm/rc.lua and customize it.
-- Press Mod4+F1 to see all keybindings.
--
-- Coming from AwesomeWM on X11? See docs/reference/deviations for the Wayland
-- differences (no xprop/xdotool/picom, xkb is compositor-side, etc.). The
-- public Lua API is preserved; X11-specific tooling is what changes.

local gears = require("gears")
local awful = require("awful")
-- Bind letter/punctuation hotkeys by keycode so they also work in the ru
-- layout. Must run before any awful.key is created (kbfix.lua).
require("kbfix").install()
-- Apps get their own systemd scope; compositor RSS watchdog (memguard.lua).
local memguard = require("memguard")
require("menufit")   -- submenus flip left/up at screen edges
require("escclose").install()   -- Esc closes all open popups/menus/tooltips
require("awful.autofocus")
local wibox = require("wibox")
local beautiful = require("beautiful")
local dpi = beautiful.xresources.apply_dpi
local naughty = require("naughty")
local ruled = require("ruled")
local hotkeys_popup = require("awful.hotkeys_popup")

-- Error handling
naughty.connect_signal("request::display_error", function(message, startup)
    naughty.notification {
        urgency = "critical",
        title   = "Oops, an error happened"..(startup and " during startup!" or "!"),
        message = message
    }
end)

-- Show notification if the config pre-scan found X11-specific patterns.
-- The scan matches words anywhere, even app ids in the floating list (Qt/GTK
-- theme tools), which it only rates as info ("... works"), so those don't get
-- the popup; `somewm --check` still lists them.
if awesome.x11_fallback_info
    and not tostring(awesome.x11_fallback_info.pattern or ""):find("theme tool", 1, true) then
    gears.timer.delayed_call(function()
        local info = awesome.x11_fallback_info
        local msg = string.format(
            "Your config contains X11-specific code that won't work on Wayland. " ..
            "It was loaded anyway; the code below will not do anything.\n\n" ..
            "File: %s:%d\n" ..
            "Pattern: %s\n" ..
            "Code: %s\n\n" ..
            "Suggestion: %s\n\n" ..
            "Run `somewm --check` on your config for the full list.",
            info.config_path or "unknown",
            info.line_number or 0,
            info.pattern or "unknown",
            info.line_content or "",
            info.suggestion or "See somewm migration guide"
        )
        naughty.notification {
            urgency = "critical",
            title   = "Config contains X11 patterns",
            message = msg,
            timeout = 0
        }
    end)
end

-- Theme: persisted in ~/.config/somewm/theme, defaults to gruvbox
local theme_file = (os.getenv("XDG_CONFIG_HOME") or os.getenv("HOME") .. "/.config") .. "/somewm/theme"
local theme_name = "gruvbox"
do
    local f = io.open(theme_file, "r")
    if f then
        local name = f:read("*l")
        if name and name ~= "" then theme_name = name end
        f:close()
    end
end

-- Simple theme switcher that writes the selected theme to a file and restarts somewm.
local function switch_theme(name)
    local dir = (os.getenv("XDG_CONFIG_HOME") or os.getenv("HOME") .. "/.config") .. "/somewm"
    os.execute("mkdir -p " .. dir)
    local f = io.open(theme_file, "w")
    if f then
        f:write(name .. "\n")
        f:close()
    end
    awesome.restart()
end

beautiful.init(gears.filesystem.get_themes_dir() .. theme_name .. "/theme.lua")
-- Built-in spawn cursor off: it showed "watch" for EVERY awful.spawn and, on
-- Wayland, the startup token is
-- only consumed by GUI apps that activate with it, so CLI spawns (wl-copy,
-- notify-send, ...) left a frozen watch cursor for 20s. spawncursor.lua
-- does it for GUI apps only.
beautiful.enable_spawn_cursor = false
-- Base background = Worker file manager's (palette 0, #1f1f1f): every theme
-- colour equal to the theme's bg_normal (incl. "<bg>00"-style alpha variants)
-- is swapped, so wibar/tasklist/notifications/popups all follow.
do
    local BASE_BG = "#1f1f1f"
    -- Raised surfaces (pills, hover, selection = ui.C.bg1): a neutral grey a
    -- notch above the base instead of the theme's warm #3c3836.
    local RAISED_BG = "#2a2a2a"
    local th = beautiful.get()
    local function swap(from, to)
        local old = (from or ""):lower():sub(1, 7)
        if not old:match("^#%x%x%x%x%x%x$") or old == to then return end
        for k, v in pairs(th) do
            if type(v) == "string" and v:lower():sub(1, 7) == old then
                th[k] = to .. v:sub(8)
            end
        end
    end
    swap(th.bg_normal, BASE_BG)
    swap(th.bg_focus, RAISED_BG)
end
-- Hover tooltips attach below the hovered leaf widget (text/icon inside the
-- 26px bar), so with no gap they overlap the bar edge. Must be set before any
-- awful.tooltip is created (read at construction).
beautiful.tooltip_gaps = dpi(10)
-- Urgent workspaces/tabs: dark red tint + red text instead of the theme's
-- solid bright red (notifications keep beautiful.bg_urgent).
beautiful.taglist_bg_urgent  = "#562f2b"   -- ~22% #fb4934 over #282828
beautiful.taglist_fg_urgent  = "#fb4934"
beautiful.tasklist_bg_urgent = "#562f2b"
beautiful.tasklist_fg_urgent = "#fb4934"
beautiful.bg_systray = "#00000000"   -- tray follows the bar's (dynamic) background, barfade.lua
-- tray icon spacing 7 + 3px hover padding each side = the old 13px gaps; desaturation
require("traystyle").setup { spacing = beautiful.xresources.apply_dpi(7) }
-- hot reloads left the old tray items in the C-side list: duplicate icons (traydedupe.lua)
require("traydedupe").setup()
-- Maximized (and fullscreen) windows are borderless: somewm's default. The
-- border isn't recomputed when maximized changes, so ask for it explicitly.
client.connect_signal("property::maximized", function(c)
    c:emit_signal("request::border", "maximized", {})
end)

-- A lone window on the screen (only one visible, non-minimized) is
-- borderless too, like a maximized one. Runs after the stock border handler.
do
    local function visible_on(s)
        local n, list = 0, {}
        for _, c in ipairs(s.clients) do
            if not c.minimized then n = n + 1; list[n] = c end
        end
        return list
    end
    client.connect_signal("request::border", function(c)
        -- _border_width (not border_width): setting the public property marks it
        -- user-chosen and the stock handler would never restore it.
        if c.valid and c.screen and c:isvisible() and #visible_on(c.screen) == 1 then
            c._border_width = 0
        end
    end)
    local pending = false
    local function refresh()
        if pending then return end
        pending = true
        gears.timer.delayed_call(function()
            pending = false
            for _, c in ipairs(client.get()) do
                if c.valid then c:emit_signal("request::border", "solo", {}) end
            end
        end)
    end
    for _, sig in ipairs { "request::manage", "request::unmanage", "property::minimized",
        "tagged", "untagged", "property::screen", "property::sticky" } do
        client.connect_signal(sig, refresh)
    end
    tag.connect_signal("property::selected", refresh)
end

-- 2nd, 3rd… window of the same app: another shade of the accent (instanceshade.lua)
require("instanceshade").setup()

-- Setup the menu/launcher with an "s" instead of AwesomeWM's "a".
-- Same blocky style as beautiful.theme_assets.gen_awesome_name (the "s" letter
-- is letter 3 in the "awesome" wordmark): a square filled with `fg`, with two
-- thin horizontal cuts in `bg` at y=1/3 (right two-thirds) and y=2/3 (left
-- two-thirds).
do
    local cairo = require("lgi").cairo
    local size = beautiful.menu_height
    local fg   = beautiful.wallpaper_logo_color or beautiful.fg_focus
    local bg   = beautiful.wibar_bg or beautiful.bg_normal

    local img = cairo.ImageSurface(cairo.Format.ARGB32, size, size)
    local cr  = cairo.Context(img)
    cr:set_line_width(size / 18)

    cr:set_source(gears.color(fg))
    cr:rectangle(0, 0, size, size)
    cr:fill()

    if bg then
        cr:set_source(gears.color(bg))
    else
        cr:set_operator(cairo.Operator.CLEAR)
    end
    cr:move_to(size/3, size/3); cr:rel_line_to(size*2/3, 0); cr:stroke()
    cr:move_to(0, size*2/3);    cr:rel_line_to(size*2/3, 0); cr:stroke()
    cr:set_operator(cairo.Operator.OVER)

    beautiful.awesome_icon = img
end

-- Tighter gaps than the theme default (8px) and no border flicker on single windows.
beautiful.useless_gap = dpi(4)
beautiful.gap_single_client = false

-- GNOME workspaces + auto-move-windows
workspaces = require("workspaces")
require("kblayout").setup()   -- per-app keyboard layout (kblayout.lua)
require("remotedesktop").setup { pointer_scale = 1.3 }   -- GSConnect phone control; raise for a faster pointer
local gsc = require("gsconnect")   -- GSConnect autostart + phone widget (gsconnect.lua)
gsc.setup()
local dim = require("dim")      -- dim unfocused windows (dim.lua)
require("mousewarp")             -- pointer follows keyboard focus + centres on pickers (mousewarp.lua)
dim.setup { darken = 0.30 }   -- black overlay alpha on unfocused windows
awful.keyboard.append_global_keybindings({
    awful.key({ "Mod4", "Shift" }, "d", function()   -- modkey is defined further down
        local on = dim.toggle()
        naughty.notification { title = "Inactive dimming", text = on and "on" or "off", timeout = 1.5 }
    end, { description = "toggle inactive window dimming", group = "client" }),
})
workspaces.setup()
require("authprompt").setup()     -- password prompts: focused + on top (authprompt.lua)

-- Lockscreen (must be after beautiful.init)
require("lockscreen").init()

-- Defaults
-- Change these to your preferred terminal and editor, or use xdg-terminal and xdg-editor if available.
local terminal = require("gears").filesystem.get_configuration_dir() .. "footmux"   -- foot + tmux
local editor = os.getenv("EDITOR") or "nano"
local editor_cmd = terminal .. " -e " .. editor
local modkey = "Mod4"
require("awful.completion").default_shell = "bash"   -- run-prompt completion
require("keyrepeat").setup()   -- held keys repeat inside the run prompt
require("bartext").setup()     -- centre top-bar text with the icons (see s.mywibox._text_lift)
require("kbdlight").setup()    -- OSD when Fn+Space changes the keyboard backlight

-- Bar widgets: CPU/RAM/disk metrics + notification center (barwidgets.lua)
local barwidgets = require("barwidgets")
local vpn = require("vpn")   -- VPN switcher + public IP (vpn.lua)
local netw = require("netwidgets")   -- Wi-Fi + Bluetooth icons by the tray
local battery = require("battery")    -- battery icon + low-battery warnings
netw.setup { terminal = terminal }
local volume = require("volume")   -- volume icon + device menu (volume.lua)
volume.setup { mixer = "pwvucontrol" }
require("sharedetect").setup()   -- Do Not Disturb while the screen is shared (sharedetect.lua)
require("dndsound").setup()       -- DND also mutes Slack/Telegram/Viber sounds + ringtones (dndsound.lua)
local clipboard = require("clipboard")   -- cliphist history + Alt+F3 picker (clipboard.lua)
clipboard.setup()
barwidgets.setup { terminal = terminal }
require("gpuwatch").setup()       -- GPU overload / hang alerts, names the app (gpuwatch.lua)
-- Weather in the clock panel; pin a place with { lat = .., lon = .., name = ".." }
require("weather").setup {}
-- Claude assistant: bar icon (status), quick-ask popup, session jumper (claude.lua)
local claude = require("claude")
claude.setup { terminal = terminal, cwd = os.getenv("HOME") .. "/claude" }
-- ChatGPT: plan limits, quick-ask popup and Codex sessions (chatgpt.lua)
local chatgpt = require("chatgpt")
chatgpt.setup { terminal = terminal, cwd = os.getenv("HOME") .. "/claude" }

-- ============================================================
-- User customization (uncomment to enable)
-- ============================================================

-- Keyboard: same as GNOME input-sources/xkb-options (Alt+Shift or Mod4+space toggles).
awful.input.xkb_layout  = "us,ru"
awful.input.xkb_options = "lv3:ralt_switch,grp:alt_shift_toggle"
awful.input.keyboard_repeat_delay = 500   -- GNOME delay
awful.input.keyboard_repeat_rate  = 40    -- was 33 (GNOME 30ms); 40/s = 25ms

-- Touchpad: GNOME peripherals.touchpad
awful.input.tap_to_click          = 1
awful.input.natural_scrolling     = 0
awful.input.disable_while_typing  = 0
awful.input.click_method          = "clickfinger"
awful.input.accel_speed           = 0.37

-- Autostart. awesome.restart() is an in-process reload, so anything spawned
-- here runs again on every reload unless guarded: tray-only apps have no
-- client window, which defeats spawn.once, hence the pgrep guards.
local function spawn_unless_running(name, cmd)
    awful.spawn.with_shell("pgrep -x " .. name .. " >/dev/null || exec " .. memguard.scoped(cmd, name))
end
spawn_unless_running("1password", "/opt/1Password/1password --silent")
spawn_unless_running("slack", "/usr/bin/slack --gtk-version=3 -s")
spawn_unless_running("Telegram", "/usr/bin/Telegram")
-- polkit agent: admin password prompts (pkexec, disks, 1Password system unlock)
local polkit_agent = "/usr/lib/polkit-gnome/polkit-gnome-authentication-agent-1"
if gears.filesystem.file_executable(polkit_agent) then
    spawn_unless_running("polkit-gnome-au", polkit_agent)   -- comm is cut to 15 chars
end

-- Portals race somewm's own dbus-update-activation-environment at login: one
-- started a moment too early has no WAYLAND_DISPLAY/DISPLAY and passes that
-- to every app it launches (Telegram "Open with" → VLC without a display falls
-- back to its console UI and quits). Restart any such portal once the session
-- environment is in place.
gears.timer.start_new(5, function()
    awful.spawn.with_shell([[
        for s in xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-wlr; do
            p=$(systemctl --user show -p MainPID --value $s.service)
            [ "${p:-0}" -gt 0 ] || continue
            tr '\0' '\n' < /proc/$p/environ | grep -q '^WAYLAND_DISPLAY=' \
                || systemctl --user restart $s.service
        done]])
    return false
end)

-- Locking: lock before suspend/hibernate (lid close; swayidle holds a logind
-- delay lock until the lock is up), lock after 10 min idle, screen off at 11.
-- Video/meeting apps that inhibit idle pause the timers: Wayland idle-inhibit
-- (mpv, browsers) natively, D-Bus org.freedesktop.ScreenSaver (VLC 3, ...)
-- via screensaver.lua.
local screensaver = require("screensaver")
screensaver.setup()
require("callawake").setup()    -- no auto-lock during calls (callawake.lua)
spawn_unless_running("swayidle", "swayidle -w before-sleep 'somewm-client lock'")
awesome.set_idle_timeout("auto-lock", 600, function() awesome.lock() end)
awesome.set_idle_timeout("screen-off", 660, function() awesome.dpms_off() end)
require("cursorhide").setup()   -- hide the mouse cursor after 4s without motion
require("spawncursor").setup()  -- busy wallpaper cursor only while a GUI app starts
-- Mod4+Shift+i: pause auto-lock / screen-off (presenting, reading)
awful.keyboard.append_global_keybindings({ awful.key {
    modifiers = { modkey, "Shift" }, key = "i",
    on_press = function()
        local on = screensaver.toggle_manual()
        naughty.notification { title = "Auto-lock",
            text = on and "Paused (Mod4+Shift+i to resume)" or "Resumed", timeout = 2 }
    end,
    description = "pause/resume auto-lock", group = "somewm",
} })

-- Menu
local theme_menu = {
    { "gruvbox",    function() switch_theme("gruvbox") end },
    { "catppuccin", function() switch_theme("catppuccin") end },
    { "nord",       function() switch_theme("nord") end },
}

local menu_items = {
   { "hotkeys", function() hotkeys_popup.show_help(nil, awful.screen.focused()) end },
   { "terminal", function() awful.spawn(terminal) end },
   { "theme", theme_menu },
   { "edit config", editor_cmd .. " " .. awesome.conffile },
   { "restart", awesome.restart },
   { "quit", function() awesome.quit() end },
}

-- Power: suspend/hibernate lock first (swayidle before-sleep → somewm-client lock)
local power_items = {
   { "lock",      function() awesome.lock() end },
   { "logout",    function() awesome.quit() end },   -- ends somewm-session → back to GDM
   { "sleep",     function() awful.spawn({ "systemctl", "suspend" }) end },
   { "hibernate", function() awful.spawn({ "systemctl", "hibernate" }) end },
   { "reboot",    function() awful.spawn({ "systemctl", "reboot" }) end },
   { "shutdown",  function() awful.spawn({ "systemctl", "poweroff" }) end },
}

local wallpaper = require("wallpaper")   -- selector: desktop right-click → wallpaper
local mainmenu_items = { { "somewm", menu_items, beautiful.awesome_icon },
                         { "wallpaper", wallpaper.menu_items() },
                         { "open terminal", terminal },
                         { "power", power_items },
                       }
mymainmenu = awful.menu({ items = mainmenu_items })


-- Layouts
-- Signal-driven layout registration. Fires once at startup; config code appends
-- to the layouts list so multiple chunks (defaults + user additions) can compose.
tag.connect_signal("request::default_layouts", function()
    awful.layout.append_default_layouts({
        awful.layout.suit.tile,
        awful.layout.suit.max,
        awful.layout.suit.fair,
        awful.layout.suit.tile.bottom,
        awful.layout.suit.spiral.dwindle,
        awful.layout.suit.floating,
    })
end)

-- Wallpaper
screen.connect_signal("request::wallpaper", function(s)
    if wallpaper.apply(s) then return end
    local colors = beautiful.wallpaper_colors
    if colors then
        local logo_size = dpi(200)
        local logo_color = beautiful.wallpaper_logo_color
        local logo_path = gears.filesystem.get_themes_dir() .. "../icons/somewm-logo.svg"

        -- Recolor logo to match theme
        local logo_widget = nil
        if logo_color then
            local logo_image = gears.color.recolor_image(logo_path, logo_color)
            logo_widget = {
                {
                    image         = logo_image,
                    forced_height = logo_size,
                    forced_width  = logo_size,
                    widget        = wibox.widget.imagebox,
                },
                valign = "center",
                halign = "center",
                widget = wibox.container.place,
            }
        end

        awful.wallpaper {
            screen = s,
            bg     = {
                type  = "linear",
                from  = { 0, 0 },
                to    = { s.geometry.width, s.geometry.height },
                stops = { { 0, colors[1] }, { 1, colors[2] } },
            },
            widget = logo_widget,
        }
    elseif beautiful.wallpaper then
        awful.wallpaper {
            screen = s,
            widget = {
                {
                    image     = beautiful.wallpaper,
                    upscale   = true,
                    downscale = true,
                    widget    = wibox.widget.imagebox,
                },
                valign = "center",
                halign = "center",
                widget = wibox.container.place,
            }
        }
    else
        awful.wallpaper { screen = s, bg = beautiful.bg_normal or "#222222" }
    end
end)

-- Tag persistence across monitor hotplug
-- The save handler lives in awful.permissions.tag_screen and stores tag
-- metadata into awful.permissions.saved_tags keyed by connector name.
-- To disable or replace it:
--   tag.disconnect_signal("request::screen", awful.permissions.tag_screen)

-- Wibar

-- Clock + GNOME-style notification/calendar panel lives in barwidgets.lua
-- (barwidgets.clock(s) inside the wibar below).

-- Keyboard layout indicator (EN/RU), next to wifi/bt. Click switches layout.
local mykbdlayout
do
    local names = { us = "en", ru = "ru" }
    local text = wibox.widget { widget = wibox.widget.textbox, halign = "center" }
    local function groups()
        local out = {}
        -- "pc+us+ru:2+..." -> { "us", "ru" }
        for part in (awesome.xkb_get_group_names() or ""):gmatch("[^+]+") do
            local name = part:match("^(%a%a%a?)[%(:]?") 
            if name and name ~= "pc" and not part:find("_") and not part:find("lv3") then
                out[#out + 1] = name
            end
        end
        return out
    end
    local function update()
        local g = groups()
        local cur = g[(awesome.xkb_get_layout_group() or 0) + 1] or "?"
        text:set_markup("<b>" .. (names[cur] or cur:lower()) .. "</b>")
    end
    mykbdlayout = wibox.widget {
        { text, left = dpi(5), right = dpi(5), widget = wibox.container.margin },
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    local function wrapped()
        return wibox.widget { mykbdlayout, top = dpi(3), bottom = dpi(3), widget = wibox.container.margin }
    end
    -- left click: next layout, right click: previous
    local function step(d)
        local n = math.max(#groups(), 1)
        awesome.xkb_set_layout_group(((awesome.xkb_get_layout_group() or 0) + d) % n)
    end
    mykbdlayout:buttons {
        awful.button({}, 1, function() step(1) end),
        awful.button({}, 3, function() step(-1) end),
    }
    awesome.connect_signal("xkb::group_changed", function()
        update()
        local full = { us = "English", ru = "Русский" }
        local cur = groups()[(awesome.xkb_get_layout_group() or 0) + 1] or "?"
        require("osd").kbd_layout(full[cur] or cur:upper())
    end)
    awesome.connect_signal("xkb::map_changed", update)
    update()
    mykbdlayout = wrapped()
end

local ui = require("ui")   -- after beautiful.init: ui reads the theme palette

-- Fires once per screen at startup AND on monitor hotplug. Restore saved tags
-- if this connector was previously seen; otherwise create the default set.
screen.connect_signal("request::desktop_decoration", function(s)
    -- Restore saved tags if this output was previously removed
    local output_name = s.output and s.output.name
    local restore = output_name and awful.permissions.saved_tags[output_name]
    if restore then
        awful.permissions.saved_tags[output_name] = nil
        local client_tags = {}
        for _, td in ipairs(restore) do
            local t = awful.tag.add(td.name, {
                screen = s,
                layout = td.layout,
                master_width_factor = td.master_width_factor,
                master_count = td.master_count,
                gap = td.gap,
                selected = td.selected,
            })
            for _, c in ipairs(td.clients) do
                if c.valid then
                    if not client_tags[c] then
                        client_tags[c] = {}
                    end
                    table.insert(client_tags[c], t)
                end
            end
        end
        for c, tags in pairs(client_tags) do
            c:move_to_screen(s)
            c:tags(tags)
        end
    else
        workspaces.create_tags(s, awful.layout.layouts[1])
    end

    -- Alt+F2 run prompt: Tab = complete (cycles), Up/Down = history,
    -- Ctrl+R = history search; history in ~/.cache/somewm/history.
    -- Completion must use bash: somewm wraps io.popen in `sh -c "<cmd>"`
    -- (double quotes), so the zsh completer's $vars get expanded by the
    -- outer sh and it returns nothing. bash's `compgen` survives the wrapper.
    -- Ctrl+V pastes the CLIPBOARD at the cursor (keyrepeat.lua; built-in
    -- Shift+Insert pastes PRIMARY).
    s.mypromptbox = awful.widget.prompt {
        prompt      = "> ",
        history_max = 200,
        -- Run through a shell so ~, $VARS, globs, pipes work as in a terminal.
        -- Not with_shell = true: that skips awful.spawn, hence memguard's scope.
        exe_callback = function(cmd)
            if not cmd:match("%S") then return end
            awful.spawn(require("memguard").scoped(
                { os.getenv("SHELL") or "/bin/sh", "-c", cmd },
                cmd:match("^%s*(%S+)"):match("([^/]+)$")))
        end,
    }

    s.mylayoutbox = awful.widget.layoutbox {
        screen  = s,
        buttons = {
            awful.button({ }, 1, function() awful.layout.inc(1); require("osd").layout() end),
            awful.button({ }, 3, function() awful.layout.inc(-1); require("osd").layout() end),
            awful.button({ }, 4, function() awful.layout.inc(-1); require("osd").layout() end),
            awful.button({ }, 5, function() awful.layout.inc(1); require("osd").layout() end),
        }
    }

    s.mytaglist = awful.widget.taglist {
        screen  = s,
        filter  = awful.widget.taglist.filter.noempty, -- space-bar: hide empty workspaces
        buttons = {
            awful.button({ }, 1, function(t) t:view_only() end),
            awful.button({ modkey }, 1, function(t)
                                            workspaces.move(client.focus, t)
                                        end),
            awful.button({ }, 3, awful.tag.viewtoggle),
            awful.button({ modkey }, 3, function(t)
                                            if client.focus then
                                                client.focus:toggle_tag(t)
                                            end
                                        end),
            awful.button({ }, 4, function(t) awful.tag.viewprev(t.screen) end),
            awful.button({ }, 5, function(t) awful.tag.viewnext(t.screen) end),
        },
        -- Selected workspace = underline (no bg change). The underline bar's
        -- colour is toggled per tag; bg_focus is cleared via style.
        style = { bg_focus = "#00000000" },
        widget_template = {
            {
                {
                    {
                        {
                            { id = "icon_role", widget = wibox.widget.imagebox },
                            { id = "text_role", widget = wibox.widget.textbox },
                            layout = wibox.layout.fixed.horizontal,
                        },
                        left   = dpi(6),
                        right  = dpi(6),
                        top    = dpi(2),  -- balances the underline, keeps text centred
                        widget = wibox.container.margin,
                    },
                    -- hover highlight inside the underline margin (a shape clips
                    -- its children, so outside it would cut the underline off):
                    -- 24px tall here; insets 3/1 make it bar rows 3..22
                    id     = "hover_role",
                    widget = wibox.container.background,
                },
                id     = "underline",  -- margin colour paints the bottom strip
                bottom = dpi(2),
                widget = wibox.container.margin,
            },
            id     = "background_role",
            widget = wibox.container.background,
            create_callback = function(self, t)
                require("ui").hover_attach(self:get_children_by_id("hover_role")[1], { inset_top = 3, inset_bottom = 1 })
                self:get_children_by_id("underline")[1].color = t.selected and require("ui").C.border or "#00000000"
            end,
            update_callback = function(self, t)
                self:get_children_by_id("underline")[1].color = t.selected and require("ui").C.border or "#00000000"
            end,
        },
    }

    -- Tab state markers: orange P = pinned on top, blue M = maximized.
    local function tab_marks(self, c)
        local m = {}
        if c.ontop then m[#m + 1] = '<span foreground="#fe8019"><b>P</b></span>' end
        if c.maximized then m[#m + 1] = '<span foreground="#83a598"><b>M</b></span>' end
        local tb = self:get_children_by_id("marks_role")[1]
        tb.markup = table.concat(m, " ")
        tb.visible = #m > 0
    end

    s.mytasklist = awful.widget.tasklist {
        screen  = s,
        filter  = awful.widget.tasklist.filter.currenttags,
        buttons = {
            awful.button({ }, 1, function (c)
                c:activate { context = "tasklist", action = "toggle_minimization" }
            end),
            awful.button({ }, 3, function() awful.menu.client_list { theme = { width = 250 } } end),
            awful.button({ }, 4, function() awful.client.focus.byidx(-1) end),
            awful.button({ }, 5, function() awful.client.focus.byidx( 1) end),
        },
        layout = {
            spacing          = dpi(4),
            max_widget_size  = dpi(260),  -- tabs share the width, capped
            layout           = wibox.layout.flex.horizontal,
        },
        -- Focused window = underline (no bg change), matching the taglist.
        style = { bg_focus = "#00000000" },
        widget_template = {
            {
            {
            {
                {
                    { id = "icon_role", widget = awful.widget.clienticon },
                    id     = "icon_margin_role",
                    left   = dpi(6),
                    right  = dpi(2),
                    top    = dpi(4),
                    bottom = dpi(4),
                    widget = wibox.container.margin,
                },
                {   -- state markers: P = pinned on top, M = maximized
                    {
                        id      = "marks_role",
                        visible = false,
                        widget  = wibox.widget.textbox,
                    },
                    right  = dpi(4),
                    widget = wibox.container.margin,
                },
                {
                    -- A paused scroll clips the title, so a task can shrink
                    -- below its title, which then ends in an ellipsis.
                    {
                        {
                            { id = "text_role", widget = wibox.widget.textbox },
                            id     = "title_role",
                            widget = wibox.container.scroll.horizontal,
                        },
                        halign = "left",
                        widget = wibox.container.place,
                    },
                    id     = "text_margin_role",
                    right  = dpi(6),
                    widget = wibox.container.margin,
                },
                layout = wibox.layout.fixed.horizontal,
            },
            id     = "hover_role",   -- hover highlight above the underline (shape clips children)
            widget = wibox.container.background,
            },
            id     = "underline",  -- focused window = strip in its border colour (instanceshade.lua)
            bottom = dpi(2),
            widget = wibox.container.margin,
            },
            id     = "background_role",
            widget = wibox.container.background,
            create_callback = function(self, c)
                require("ui").hover_attach(self:get_children_by_id("hover_role")[1])
                self:get_children_by_id("title_role")[1]:pause()
                self:get_children_by_id("underline")[1].color = c.active and require("instanceshade").color(c) or "#00000000"
                tab_marks(self, c)
            end,
            update_callback = function(self, c)
                self:get_children_by_id("underline")[1].color = c.active and require("instanceshade").color(c) or "#00000000"
                tab_marks(self, c)
            end,
        },
    }

    s.mywibox = awful.wibar {
        position  = "top",
        screen    = s,
        height    = dpi(26),
        widget    = {
            layout = wibox.layout.align.horizontal,
            expand = "none",
            {
                layout = wibox.layout.fixed.horizontal,
                { widget = wibox.container.margin, left = dpi(6), s.mytaglist },
                -- tmux sessions whose window was closed: hidden when none
                -- (gap inside the wrapper, so it goes away with it)
                require("tmuxsessions").widget(function(w)
                    return wibox.widget { widget = wibox.container.margin, left = dpi(6),
                        ui.hover(w, { inset = 3, pad = 5, key = "tmux" }) }
                end),
                { widget = wibox.container.margin, left = dpi(8), s.mypromptbox },
            },
            {
                {   -- pills: no own background, highlight on hover (ui.hover)
                    ui.hover(vpn.ip_widget(), { key = "vpn" }),
                    ui.hover(barwidgets.clock(s), { key = "clock" }),
                    ui.hover(barwidgets.metrics()),
                    spacing = dpi(6),
                    layout  = wibox.layout.fixed.horizontal,
                },
                top    = dpi(3),
                bottom = dpi(3),
                widget = wibox.container.margin,
            },
            {
                layout = wibox.layout.fixed.horizontal,
                spacing = dpi(2),   -- ChatGPT, Claude and the tray sit close together
                ui.hover(chatgpt.widget(), { inset = 3, pad = 3, key = "chatgpt" }),
                ui.hover(claude.widget(), { inset = 3, pad = 3, key = "claude" }),
                {   -- each tray icon gets a hover highlight (traystyle.hoverable)
                    require("traystyle").hoverable(wibox.widget { base_size = dpi(16), widget = wibox.widget.systray }),
                    top = dpi(3), bottom = dpi(3), left = dpi(2), right = dpi(9),
                    widget = wibox.container.margin,
                },
                {   -- spacing 2 + pad 3 each side keeps the old 8px rhythm
                    -- removable + network drives: hidden (hover padding included) when none present
                    require("capture").widget(function(w) return ui.hover(w, { inset = 3, pad = 3 }) end),
                    require("drives").widget(function(w) return ui.hover(w, { inset = 3, pad = 3 }) end),
                    ui.hover(mykbdlayout, { inset = 3 }),
                    ui.hover(netw.wifi(),      { inset = 3, pad = 3, key = "wifi" }),
                    ui.hover(netw.bluetooth(), { inset = 3, pad = 3, key = "bluetooth" }),
                    require("displays").widget(function(w) return ui.hover(w, { inset = 3, pad = 3, key = "displays" }) end),
                    ui.hover(gsc.widget(),     { inset = 3, pad = 3, key = "gsconnect" }),
                    ui.hover(volume.widget(),  { inset = 3, pad = 3, key = "volume" }),
                    ui.hover(battery.widget(), { inset = 3, pad = 3 }),
                    spacing = dpi(2),
                    layout  = wibox.layout.fixed.horizontal,
                },
                {   -- layout icon at 16px, same as the status icons
                    ui.hover(wibox.widget { s.mylayoutbox, top = dpi(5), bottom = dpi(5), left = dpi(3), right = dpi(3),
                               widget = wibox.container.margin }, { inset = 3 }),
                    left = dpi(9), right = dpi(5),
                    widget = wibox.container.margin,
                },
            },
        }
    }

    s.mywibox._text_lift = dpi(2)
    ui.column_hits(s.mywibox)       -- top screen edge still hovers/clicks/scrolls the pills   -- bartext.lua: lift text ~1px to the icons' centre

    -- Bottom bar: open-app tabs for the current workspace
    s.mytaskbar = awful.wibar {
        position = "bottom",
        screen   = s,
        height   = dpi(28),
        widget   = {
            {
                s.mytasklist,
                halign = "center",          -- tabs centred in the bar
                content_fill_vertical = true,
                widget = wibox.container.place,
            },
            left = dpi(4), right = dpi(4), top = dpi(2), bottom = dpi(2),
            widget = wibox.container.margin,
        },
    }

    -- semi-transparent bars, solid while a window touches them (barfade.lua)
    require("barfade").attach(s, { s.mywibox, s.mytaskbar })
    -- bottom bar hidden while the workspace has a single window (taskbarhide.lua)
    require("taskbarhide").attach(s, s.mytaskbar)
end)

-- Mouse bindings
awful.mouse.append_global_mousebindings({
    awful.button({ }, 3, function () mymainmenu:toggle() end),
    awful.button({ }, 4, awful.tag.viewprev),
    awful.button({ }, 5, awful.tag.viewnext),
})

-- ============================================================
-- Key bindings (GNOME habits + tiling). Mod4+F1 shows them all.
-- ============================================================
local ror = require("runorraise")
local HOME = os.getenv("HOME")

-- somewm / session
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "F1", hotkeys_popup.show_help,
        { description = "show help", group = "somewm" }),
    awful.key({ modkey }, "w", function() mymainmenu:show() end,
        { description = "show main menu", group = "somewm" }),
    awful.key({ modkey, "Control" }, "r", awesome.restart,
        { description = "reload somewm", group = "somewm" }),
    awful.key({ modkey, "Control", "Shift" }, "q", awesome.quit,
        { description = "quit somewm", group = "somewm" }),
    awful.key({ modkey, "Shift" }, "Escape", function() awesome.lock() end,
        { description = "lock screen", group = "somewm" }),
    awful.key({ modkey, "Shift" }, "x", function()
        awful.prompt.run {
            prompt       = "Run Lua code: ",
            textbox      = awful.screen.focused().mypromptbox.widget,
            exe_callback = function(s) return assert((loadstring or load)(s))() end,
            history_path = gears.filesystem.get_cache_dir() .. "history_eval",
        }
    end, { description = "lua execute prompt", group = "somewm" }),
    awful.key({ modkey }, "x", function() barwidgets.toggle_center() end,
        { description = "notifications + calendar", group = "somewm" }),
    awful.key({ modkey }, "#31", function() require("tmuxsessions").toggle_by_key() end,   -- #31 = i, layout-independent
        { description = "detached tmux sessions", group = "somewm" }),
    awful.key({ modkey }, "#40", function() barwidgets.toggle_dnd() end,   -- #40 = d, layout-independent
        { description = "toggle Do Not Disturb", group = "somewm" }),
    -- (keyboard us/ru switch: Alt+Shift via xkb grp:alt_shift_toggle, or the EN/RU indicator)
    awful.key({ modkey }, "space", function() awful.layout.inc(1); require("osd").layout() end,
        { description = "next window layout", group = "layout" }),
    awful.key({ modkey, "Control" }, "space", function() awful.layout.inc(-1); require("osd").layout() end,
        { description = "previous window layout", group = "layout" }),
})

-- launchers
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "a", function() claude.toggle() end,
        { description = "Claude quick ask", group = "launcher" }),
    awful.key({ modkey, "Shift" }, "a", function() claude.toggle_history() end,
        { description = "Claude session history", group = "launcher" }),
    awful.key({ modkey }, "g", function() chatgpt.toggle() end,
        { description = "ChatGPT quick ask", group = "launcher" }),
    awful.key({ modkey, "Shift" }, "g", function() chatgpt.toggle_history() end,
        { description = "ChatGPT session history", group = "launcher" }),
    -- app launcher = Win tap (winkey.lua, set up below)
    awful.key({ "Mod1" }, "F2", function()
            workspaces.note_launch(); awful.screen.focused().mypromptbox:run()
        end, { description = "run prompt", group = "launcher" }),
    awful.key({ "Mod1" }, "F3", function() clipboard.toggle() end,
        { description = "clipboard history", group = "clipboard" }),
    awful.key({ modkey, "Shift" }, "Return", function() awful.spawn(terminal) end,
        { description = "new terminal tab", group = "launcher" }),
})

-- run-or-raise (from ~/.config/run-or-raise/shortcuts.conf)
awful.keyboard.append_global_keybindings({
    ror.key({ modkey }, "Return", terminal, { "foot" }, "terminal (jump to it)"),
    ror.key({ modkey }, "b",     "qutebrowser",       { "qutebrowser" },  "qutebrowser"),
    ror.key({ modkey }, "n",     "firefox",           { "firefox" },      "firefox"),
    ror.key({ modkey }, "z",     "Telegram",          { "telegram" },     "telegram"),
    ror.key({ modkey }, "s",     "slack",             { "slack" },        "slack"),
    ror.key({ modkey }, "j",     "tidal-hifi --enable-features=UseOzonePlatform --ozone-platform-hint=auto",
                                                      { "tidal-hifi" },   "tidal"),
    ror.key({ modkey }, "v",     "twitch",            { "twitch" },       "twitch"),
    ror.key({ modkey }, "p",     "bitwarden",         { "bitwarden" },    "bitwarden"),
    ror.key({ modkey }, "c",     "gnome-calculator",  { "calculator" },   "calculator"),
    ror.key({ modkey }, "l",     "code-oss",          { "code-oss", "code - oss" }, "code-oss"),
    ror.key({ modkey }, "grave", "worker",            { "worker" },       "worker"),
    ror.key({ modkey }, "KP_2",  "google-chrome-stable --app=https://mail.google.com/mail/u/0/#inbox",
        { "mail.google.com" }, "gmail (chrome app)"),
})

-- Run a selection-reading hotkey script (ltrans/translate) "copy first":
-- Firefox never publishes Ctrl+A selections as PRIMARY, so outside terminals
-- clear CLIPBOARD, send Ctrl+C right away and run the script with
-- CLIP_COPIED=1 (clip.sh's clip_selection_get waits for the copy, falls back
-- to PRIMARY). Terminals keep plain PRIMARY (Ctrl+C there is SIGINT).
-- Super/Shift are still physically held at this point: fake-release them
-- first so the app sees plain Ctrl+C (not Super+Ctrl+C or Ctrl+Shift+C =
-- Firefox inspector). Safe: fake keys update the same xkb state as the real
-- keyboard, releasing an unheld key is a no-op, and the later physical
-- release is a no-op too. Not waiting for the user to let go of Super
-- (a keygrabber did that before: ~1s of swallowed keys).
local function run_on_selection(argv)
    local c = client.focus
    local cls = c and (c.class or ""):lower() or ""
    if not c or cls:match("tilix") or cls:match("kitty") or cls:match("alacritty")
        or cls:match("foot") or cls:match("terminal") then
        awful.spawn(argv)
        return
    end
    awful.spawn.easy_async({ "wl-copy", "--clear" }, function()
        if client.focus ~= c then return end   -- user moved on
        for _, kc in ipairs({ 133, 134, 50, 62 }) do   -- Super_L/R, Shift_L/R
            root.fake_input("key_release", kc)
        end
        root.fake_input("key_press", 37)        -- Control_L
        root.fake_input("key_press", 54)        -- c (keycode: layout-independent)
        root.fake_input("key_release", 54)
        root.fake_input("key_release", 37)
        awful.spawn(gears.table.join({ "env", "CLIP_COPIED=1" }, argv))
    end)
end

local OLD_SHOTS = false   -- true: Print / Shift+Print use the old screenshot editor again

-- custom shortcuts (from GNOME custom-keybindings)
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "F3", function() run_on_selection({ HOME .. "/scripts/smart-translate.sh" }) end,
        { description = "translate any language → RU (RU → EN)", group = "tools" }),
    awful.key({ modkey, "Shift" }, "F3", function() run_on_selection({ HOME .. "/scripts/translate.sh", "en", "ru" }) end,
        { description = "translate RU→EN", group = "tools" }),
    -- Super+F2 / Super+Shift+F2 intentionally unbound (old PT↔RU translate).
    awful.key({ modkey }, "#29", function()   -- #29 = y, layout-independent
        workspaces.note_launch("mpv")
        awful.spawn({ HOME .. "/.config/somewm/ytplay" })
    end, { description = "play copied link in mpv", group = "launcher" }),
    awful.key({ modkey }, "k", function() run_on_selection({ HOME .. "/scripts/ltrans.sh" }) end,
        { description = "punto switch (fix layout)", group = "tools" }),
    -- Screen capture (capture.lua). Letters by keycode: #27 = r, works in ru too.
    awful.key({ "Control", "Mod1" }, "#27", function() require("capture").record("area") end,
        { description = "record area (again: stop)", group = "screenshot" }),
    awful.key({ "Control", "Mod1", "Shift" }, "#27", function() require("capture").record("screen") end,
        { description = "record whole screen (again: stop)", group = "screenshot" }),
    -- Print / Shift+Print: grim + slurp + satty (capture.lua) on trial since
    -- 2026-12-29. Roll back to the old editor: OLD_SHOTS = true, reload.
    -- Its name is split in strings: a literal name trips somewm's X11 pre-scan popup.
    awful.key({}, "Print", function()
        if not OLD_SHOTS then return require("capture").full() end
        awful.spawn({ "flame" .. "shot", "full", "--clipboard" })
    end,
        { description = "screen under the mouse → clipboard", group = "screenshot" }),
    awful.key({ "Shift" }, "Print", function()
        if not OLD_SHOTS then return require("capture").area() end
        -- portal file dialog: lives outside the editor's process, so it closes
        -- at once even when the editor is slow to exit after saving
        awful.spawn({ "env", "QT_QPA_PLATFORMTHEME=xdgdesktopportal", "flame" .. "shot", "gui" })
    end,
        { description = "select area → annotate", group = "screenshot" }),
    awful.key({ modkey }, "Print", function() require("capture").window() end,
        { description = "select window → annotate", group = "screenshot" }),
    awful.key({ "Control" }, "Print", function() require("capture").area() end,
        { description = "select area → annotate (satty)", group = "screenshot" }),
    awful.key({ modkey, "Control" }, "p", function()
        local s = awful.screenshot { interactive = true }
        s:refresh()
    end, { description = "native screenshot (region/window)", group = "screenshot" }),
})

-- displays (displays.lua): GNOME Super+P style switcher (Super+P = bitwarden here)
awful.keyboard.append_global_keybindings({
    awful.key({}, "XF86Display", function() require("displays").cycle() end,
        { description = "switch display mode (join/mirror/external/built-in)", group = "screen" }),
    awful.key({ modkey, "Shift" }, "p", function() require("displays").cycle() end,
        { description = "switch display mode (join/mirror/external/built-in)", group = "screen" }),
})

local minimized_others = setmetatable({}, { __mode = "k" })   -- tag -> clients (Super+Escape)

-- workspaces (GNOME bindings)
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "#24", function() workspaces.view_relative(-1) end,  -- #24 = q, layout-independent (works in ru)
        { description = "workspace left", group = "workspace" }),
    awful.key({ modkey }, "#26", function() workspaces.view_relative(1) end,   -- #26 = e
        { description = "workspace right", group = "workspace" }),
    awful.key({ modkey, "Shift" }, "#24", function() workspaces.move_relative(client.focus, -1) end,
        { description = "move window to workspace left", group = "workspace" }),
    awful.key({ modkey, "Shift" }, "#26", function() workspaces.move_relative(client.focus, 1) end,
        { description = "move window to workspace right", group = "workspace" }),
    -- Ctrl+Alt+Left/Right intentionally NOT bound: tmux uses them (split panes).
    awful.key({ modkey }, "End", function()
        local s = awful.screen.focused(); s.tags[#s.tags]:view_only()
    end, { description = "last workspace", group = "workspace" }),
    awful.key({ modkey, "Shift" }, "End", function()
        local c = client.focus
        if c then workspaces.move(c, c.screen.tags[#c.screen.tags]) end
    end, { description = "move window to last workspace", group = "workspace" }),
    awful.key({ modkey }, "Escape", function()
        -- Minimize every visible window on the focused screen's workspace except
        -- the focused one (and its own dialogs/parent); press again, with no
        -- other window visible, to restore them. Remembered per workspace.
        local s, f = awful.screen.focused(), client.focus
        local t = s.selected_tag
        if not t then return end
        if f and (f.screen ~= s or not f:isvisible()) then f = nil end
        local others = {}
        for _, c in ipairs(s.clients) do
            local keep = f and (c == f or c.transient_for == f or f.transient_for == c)
            if not c.minimized and not keep then others[#others + 1] = c end
        end
        if #others > 0 then
            minimized_others[t] = others
            for _, c in ipairs(others) do c.minimized = true end
            if f then f:activate { context = "minimize_others", raise = true } end
        elseif minimized_others[t] then
            local saved = minimized_others[t]
            minimized_others[t] = nil
            for k = #saved, 1, -1 do
                if saved[k].valid then saved[k].minimized = false end
            end
            local top = f or saved[1]
            if top.valid then top:activate { context = "minimize_others", raise = true } end
        end
    end, { description = "minimize all but the focused window (toggle)", group = "workspace" }),
    awful.key({ modkey, "Shift" }, "BackSpace", function()
        workspaces.forget(client.focus)
        naughty.notification { title = "Workspace memory", text = "Forgot learned workspace for this app", timeout = 2 }
    end, { description = "forget learned workspace for app", group = "workspace" }),
    awful.key {
        modifiers = { modkey }, keygroup = "numrow",
        description = "view workspace", group = "workspace",
        on_press = function(i)
            local t = awful.screen.focused().tags[i]
            if t then t:view_only() end
        end,
    },
    awful.key {
        modifiers = { modkey, "Shift" }, keygroup = "numrow",
        description = "move window to workspace", group = "workspace",
        on_press = function(i)
            local c = client.focus
            if c and c.screen.tags[i] then workspaces.move(c, c.screen.tags[i]) end
        end,
    },
    awful.key {
        modifiers = { modkey, "Control" }, keygroup = "numrow",
        description = "toggle-view workspace (merge)", group = "workspace",
        on_press = function(i)
            local t = awful.screen.focused().tags[i]
            if t then awful.tag.viewtoggle(t) end
        end,
    },
    awful.key {
        modifiers = { modkey, "Control", "Shift" }, keygroup = "numrow",
        description = "toggle window on workspace", group = "workspace",
        on_press = function(i)
            local c = client.focus
            if c and c.screen.tags[i] then c:toggle_tag(c.screen.tags[i]) end
        end,
    },
})


-- focus / window navigation (tiling)
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "Left",  function() awful.client.focus.bydirection("left")  end,
        { description = "focus left", group = "client" }),
    awful.key({ modkey }, "Right", function() awful.client.focus.bydirection("right") end,
        { description = "focus right", group = "client" }),
    -- GNOME-style: Win+Up maximize, Win+Down restore (was focus up/down)
    awful.key({ modkey }, "Up", function()
        local c = client.focus
        if c then c.maximized = true; c:raise() end
    end, { description = "maximize window", group = "client" }),
    awful.key({ modkey }, "Down", function()
        local c = client.focus
        if not c then return end
        if c.fullscreen then c.fullscreen = false end
        if c.maximized or c.maximized_horizontal or c.maximized_vertical then
            c.maximized = false
            c.maximized_horizontal = false
            c.maximized_vertical = false
        end
    end, { description = "restore window", group = "client" }),
    awful.key({ modkey, "Shift" }, "Left",  function() awful.client.swap.bydirection("left")  end,
        { description = "swap left", group = "client" }),
    awful.key({ modkey, "Shift" }, "Right", function() awful.client.swap.bydirection("right") end,
        { description = "swap right", group = "client" }),
    awful.key({ modkey, "Shift" }, "Up",    function() awful.client.swap.bydirection("up")    end,
        { description = "swap up", group = "client" }),
    awful.key({ modkey, "Shift" }, "Down",  function() awful.client.swap.bydirection("down")  end,
        { description = "swap down", group = "client" }),
    awful.key({ modkey }, "u", awful.client.urgent.jumpto,
        { description = "jump to urgent window", group = "client" }),
    awful.key({ modkey, "Control" }, "n", function()
        local c = awful.client.restore()
        if c then c:activate { raise = true, context = "key.unminimize" } end
    end, { description = "restore minimized", group = "client" }),
    awful.key({ modkey, "Mod1" }, "Left",  function() awful.screen.focus_relative(-1) end,
        { description = "focus previous monitor", group = "screen" }),
    awful.key({ modkey, "Mod1" }, "Right", function() awful.screen.focus_relative(1) end,
        { description = "focus next monitor", group = "screen" }),
})

-- In somewm maximized windows count as floating and live in a layer above
-- all tiled windows, so raising a tiled window can never put it over a
-- maximized one. When you switch to a tiled window (Alt+Tab, taskbar,
-- run-or-raise, ...) that a maximized window covers, un-maximize the
-- coverers. (Maximizing the target instead spread the state from app to app.)
do
    local USER_SWITCH = { alt_tab = true, tasklist = true, run_or_raise = true,
        ["key.unminimize"] = true, claude_session = true, launch_follow = true,
        app_open = true }
    local function covered_by_maximized(c)
        for _, o in ipairs(c.screen.clients) do
            if o ~= c and o:isvisible() and o.maximized and not o.minimized then return true end
        end
        return false
    end
    client.connect_signal("request::activate", function(c, context, hints)
        if not USER_SWITCH[context] or not (hints and hints.raise) then return end
        if c.valid and not c.floating and not c.fullscreen and covered_by_maximized(c) then
            for _, o in ipairs(c.screen.clients) do
                if o ~= c and o.maximized and o:isvisible() then o.maximized = false end
            end
            gears.timer.delayed_call(function() if c.valid then c:raise() end end)
        end
    end)
end

-- Apps that saved "maximized" (Slack, Telegram) ask for it again when their
-- window opens: ignore that for an app's first window. Later windows
-- (Telegram's photo viewer) may open maximized; Super+M works as usual.
client.connect_signal("request::manage", function(c)
    if awesome.startup then return end   -- hot reload keeps the current state
    for _, o in ipairs(client.get()) do
        if o ~= c and c.pid and o.pid == c.pid then return end
    end
    local function drop() if c.valid and c.maximized then c.maximized = false end end
    drop()
    gears.timer.start_new(0.5, function() drop(); return false end)
end)

-- Going fullscreen clears maximized (awesome core behaviour) and leaving
-- fullscreen doesn't bring it back, so a maximized Firefox that toggled
-- fullscreen (YouTube "f") dropped into the tiled layer under other
-- maximized windows. Remember the state and restore it on exit.
-- The core unsets maximized and sets fullscreen in one synchronous call, so a
-- "maximized just dropped" flag cleared by delayed_call bridges the two.
do
    client.connect_signal("property::maximized", function(c)
        if c.maximized then c._max_before_fs = nil; return end
        if c.fullscreen then return end
        c._max_dropped = true
        gears.timer.delayed_call(function() if c.valid then c._max_dropped = nil end end)
    end)
    client.connect_signal("property::fullscreen", function(c)
        if c.fullscreen then
            if c.maximized or c._max_dropped then c._max_before_fs = true end
        elseif c._max_before_fs then
            c._max_before_fs = nil
            gears.timer.delayed_call(function()
                if c.valid and not c.fullscreen then c.maximized = true; c:raise() end
            end)
        end
    end)
end

-- Alt+Tab: MRU cycling of windows on the current workspace, commit on Alt release.
do
    local list, idx, active = {}, 1, false
    local function build()
        list, idx = {}, 1
        local s = awful.screen.focused()
        for _, c in ipairs(awful.client.focus.history.list) do
            if c.valid and c.screen == s and c:isvisible() and awful.client.focus.filter(c) then
                list[#list + 1] = c
            end
        end
        for _, c in ipairs(awful.client.visible(s)) do   -- windows never focused yet
            if not gears.table.hasitem(list, c) and awful.client.focus.filter(c) then
                list[#list + 1] = c
            end
        end
    end
    local function step(d)
        if not active or #list < 2 then return end
        idx = (idx - 1 + d) % #list + 1
        list[idx]:activate { context = "alt_tab", raise = true }
    end
    -- Watchdog: if the Alt release never reaches the grabber (Alt let go
    -- before the grab was armed, focus change mid-switch, ...), the grabber
    -- would swallow every key forever. Poll the real modifier state and
    -- commit as soon as Alt is no longer held.
    local grabber, watchdog
    local function alt_held()
        for _, m in ipairs(awesome._active_modifiers or {}) do
            if m == "Mod1" then return true end
        end
        return false
    end
    watchdog = gears.timer { timeout = 0.1, callback = function()
        if not active then watchdog:stop(); return end
        if not alt_held() then grabber:stop() end
    end }
    grabber = awful.keygrabber {
        keybindings = {
            awful.key { modifiers = { "Mod1" }, key = "Tab", on_press = function() step(1) end },
            awful.key { modifiers = { "Mod1", "Shift" }, key = "Tab", on_press = function() step(-1) end },
        },
        stop_key           = "Mod1",
        stop_event         = "release",
        start_callback     = function()
            active = true
            awful.client.focus.history.disable_tracking(); build()
            watchdog:again()
        end,
        stop_callback      = function()
            active = false
            watchdog:stop()
            awful.client.focus.history.enable_tracking()
            if client.focus then awful.client.focus.history.add(client.focus) end
        end,
        export_keybindings = true,
    }
    require("appswitch").require_mod(grabber, "Mod1")   -- no ghost repeat after a quick tap
end

-- Win+Tab / Win+Shift+Tab: icon overlay over the taskbar's windows (same
-- set and order, minimized included), focus moves on every Tab (appswitch.lua).
require("appswitch").setup { modkey = modkey }
-- Win alone (tap) = app launcher, like GNOME; Win+anything is unaffected (winkey.lua)
require("winkey").setup { action = function() require("launcher").toggle() end }
gears.timer.start_new(4, function() require("launcher").preload(); return false end)   -- icons, so scrolling is smooth from the start
-- Windows that send no icon (Tilix on Wayland) get one from their .desktop
-- file + icon theme, for the taskbar and the switcher (iconfix.lua).
require("iconfix").setup { theme = "zafiro-dark" }

-- layout (tiling)
awful.keyboard.append_global_keybindings({
    awful.key({ modkey }, "equal", function() awful.tag.incmwfact(0.05) end,
        { description = "grow master", group = "layout" }),
    awful.key({ modkey }, "minus", function() awful.tag.incmwfact(-0.05) end,
        { description = "shrink master", group = "layout" }),
    awful.key({ modkey, "Shift" }, "equal", function() awful.tag.incnmaster(1, nil, true) end,
        { description = "more master windows", group = "layout" }),
    awful.key({ modkey, "Shift" }, "minus", function() awful.tag.incnmaster(-1, nil, true) end,
        { description = "fewer master windows", group = "layout" }),
    awful.key({ modkey, "Control" }, "equal", function() awful.tag.incncol(1, nil, true) end,
        { description = "more columns", group = "layout" }),
    awful.key({ modkey, "Control" }, "minus", function() awful.tag.incncol(-1, nil, true) end,
        { description = "fewer columns", group = "layout" }),
    awful.key({ modkey }, "backslash", function() awful.layout.inc(1); require("osd").layout() end,
        { description = "next layout", group = "layout" }),
    awful.key({ modkey, "Shift" }, "backslash", function() awful.layout.inc(-1); require("osd").layout() end,
        { description = "previous layout", group = "layout" }),
})

local osd = require("osd")   -- volume/brightness/mic popup (osd.lua)

-- Backlight via logind (no root, no brightnessctl needed).
-- Brightness: track the target in Lua (busctl is async, so re-reading sysfs
-- between quick steps returned the old value and steps got lost), and step
-- bigger while the key keeps coming. ThinkPad brightness keys arrive via the
-- ACPI "Video Bus" as instant press+release pairs (no compositor repeat), so
-- a held key only produces the firmware's slow repeat; acceleration makes up.
local bright = { target = nil, last = 0, streak = 0 }
_G._bright_ts = {}   -- recent press times (debug: firmware repeat rate)
-- flat = true: no acceleration (scrolling over the battery icon)
local function set_brightness(delta_pct, flat)
    local GLib_ = require("lgi").GLib
    local now = GLib_.get_monotonic_time() / 1e6
    table.insert(_G._bright_ts, now); if #_G._bright_ts > 40 then table.remove(_G._bright_ts, 1) end
    local dev = "/sys/class/backlight/intel_backlight/"
    local function rd(f) local h = io.open(dev .. f); if not h then return nil end
        local v = tonumber(h:read("*l")); h:close(); return v end
    local max = rd("max_brightness")
    if not max then return end
    local quick = now - bright.last < 0.6
    bright.streak = quick and bright.streak + 1 or 0
    bright.last = now
    local cur = (quick and bright.target) or rd("brightness")
    if not cur then return end
    local mult = flat and 1 or bright.streak >= 6 and 3 or bright.streak >= 2 and 2 or 1
    local step = math.floor(max * delta_pct * mult / 100)
    local new = math.max(math.floor(max * 0.01), math.min(max, cur + step))
    bright.target = new
    -- OSD first (drawn on the next frame), then apply: a direct logind D-Bus
    -- call (~1-2 ms, in order) instead of forking busctl per step, whose
    -- concurrent processes could also land out of order on fast presses
    osd.show("brightness", new * 100 / max)
    local lgi_ = require("lgi")
    local Gio_ = lgi_.Gio
    if bright.bus == nil then
        local ok, b = pcall(Gio_.bus_get_sync, Gio_.BusType.SYSTEM)
        bright.bus = ok and b or false
    end
    local ok, res = false, nil
    if bright.bus then ok, res = pcall(bright.bus.call_sync, bright.bus, "org.freedesktop.login1",
        "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session", "SetBrightness",
        GLib_.Variant("(ssu)", { "backlight", "intel_backlight", new }), nil, Gio_.DBusCallFlags.NONE, 200, nil) end
    if not (ok and res) then   -- lgi returns nil, err on a D-Bus error
        awful.spawn({ "busctl", "call", "org.freedesktop.login1", "/org/freedesktop/login1/session/auto",
            "org.freedesktop.login1.Session", "SetBrightness", "ssu", "backlight", "intel_backlight", tostring(new) })
    end
end
battery.on_brightness = function(delta) set_brightness(delta, true) end

-- Held volume/brightness keys repeat at the global 40/s; cap them at one
-- step per MEDIA_REPEAT seconds (0.05 = 20/s) without slowing typing.
local MEDIA_REPEAT = 0.05
local GLib = require("lgi").GLib
local function throttled(fn)
    local last = 0
    return function()
        local now = GLib.get_monotonic_time() / 1e6
        if now - last < MEDIA_REPEAT then return end
        last = now
        fn()
    end
end

-- media / hardware (GNOME volume-step 6)
local FN_WINDOW, fn_at, f1_muting = 0.3, 0, false
awful.keyboard.append_global_keybindings({
    awful.key({}, "XF86AudioRaiseVolume", throttled(function() osd.volume_step(6, 1.0) end),
        { description = "volume up", group = "media" }),
    awful.key({}, "XF86AudioLowerVolume", throttled(function() osd.volume_step(-6) end),
        { description = "volume down", group = "media" }),
    awful.key({}, "XF86AudioMute", function() osd.volume_mute_toggle() end,
        { description = "mute", group = "media" }),
    -- This ThinkPad's Fn+F1 arrives as XF86WakeUp (the Fn key itself, sometimes
    -- twice) immediately followed by a plain F1. Fn only arms; F1 within
    -- FN_WINDOW of it mutes once per press. A plain F1 is passed on to the
    -- focused app via fake_input (fake keys don't hit bindings: no loop).
    awful.key({}, "XF86WakeUp", function() fn_at = GLib.get_monotonic_time() / 1e6 end),
    awful.key({}, "F1", function()
        local now = GLib.get_monotonic_time() / 1e6
        if f1_muting then return end                  -- held Fn+F1: ignore repeats
        if now - fn_at < FN_WINDOW then
            f1_muting, fn_at = true, 0
            osd.volume_mute_toggle()
        else
            root.fake_input("key_press", 67)          -- X keycode of F1 (evdev 59 + 8)
            root.fake_input("key_release", 67)
        end
    end, function() f1_muting = false end,
        { description = "mute (Fn+F1); plain F1 passes through", group = "media" }),
    -- the micmute LED follows PipeWire's mute (kernel audio-micmute trigger)
    awful.key({}, "XF86AudioMicMute", function() osd.mic("wpctl set-mute @DEFAULT_AUDIO_SOURCE@ toggle") end,
        { description = "mic mute", group = "media" }),
    awful.key({}, "XF86AudioPlay", function() awful.spawn("playerctl play-pause") end,
        { description = "play/pause", group = "media" }),
    awful.key({}, "XF86AudioNext", function() awful.spawn("playerctl next") end,
        { description = "next track", group = "media" }),
    awful.key({}, "XF86AudioPrev", function() awful.spawn("playerctl previous") end,
        { description = "previous track", group = "media" }),
    awful.key({}, "XF86MonBrightnessUp", throttled(function() set_brightness(5) end),
        { description = "brightness up", group = "media" }),
    awful.key({}, "XF86MonBrightnessDown", throttled(function() set_brightness(-5) end),
        { description = "brightness down", group = "media" }),
})

-- Drag-to-swap for tiled windows. The stock awful.layout.move_handler asks
-- mouse.current_client, whose somewm hit test walks ALL clients (every tag,
-- hidden ones too) in creation order, ignoring stacking. A hidden maximized
-- window can "be under" the pointer, so dragging e.g. the master onto a
-- small window often didn't swap. Hit-test visible tiled windows instead.
client.disconnect_signal("request::geometry", awful.layout.move_handler)
client.connect_signal("request::geometry", function(c, context)
    if context ~= "mouse.move" or c.floating then return end
    if mouse.screen ~= c.screen then c.screen = mouse.screen end
    local t = c.screen.selected_tag
    if not t or t.layout == awful.layout.suit.floating then return end
    local m = mouse.coords()
    local stack = client.get(c.screen, true)       -- bottom → top
    for i = #stack, 1, -1 do
        local o = stack[i]
        if o ~= c and o.valid and o:isvisible() and not o.floating and not o.minimized then
            local g = o:geometry()
            if m.x >= g.x and m.x < g.x + g.width and m.y >= g.y and m.y < g.y + g.height then
                c:swap(o)
                return
            end
        end
    end
end)

-- Client mouse bindings registered via signal so user code can append to the
-- defaults. The same pattern repeats below for keybindings and rules.
client.connect_signal("request::default_mousebindings", function()
    awful.mouse.append_client_mousebindings({
        awful.button({ }, 1, function(c)
            c:activate { context = "mouse_click" }
        end),
        awful.button({ modkey }, 1, function(c)
            c:activate { context = "mouse_click", action = "mouse_move" }
        end),
        awful.button({ modkey }, 3, function(c)
            c:activate { context = "mouse_click", action = "mouse_resize" }
        end),
    })
end)

client.connect_signal("request::default_keybindings", function()
    awful.keyboard.append_client_keybindings({
        awful.key({}, "F11", function(c) c.fullscreen = not c.fullscreen; c:raise() end,
            { description = "toggle fullscreen", group = "client" }),
        awful.key({ "Mod1" }, "F4", function(c) c:kill() end,
            { description = "close", group = "client" }),
        awful.key({ modkey, "Shift" }, "c", function(c) c:kill() end,
            { description = "close", group = "client" }),
        awful.key({ modkey }, "f", function(c) c.floating = not c.floating end,
            { description = "toggle floating", group = "client" }),
        awful.key({ modkey, "Control" }, "Return", function(c) c:swap(awful.client.master()) end,
            { description = "move to master", group = "client" }),
        awful.key({ modkey }, "o", function(c) c:move_to_screen() end,
            { description = "move to other monitor", group = "client" }),
        awful.key({ modkey }, "#28", function(c) c.ontop = not c.ontop end,  -- #28 = t, layout-independent (works in ru)
            { description = "toggle always on top", group = "client" }),
        awful.key({ modkey }, "comma", function(c) c.sticky = not c.sticky end,
            { description = "toggle sticky (all workspaces)", group = "client" }),
        awful.key({ "Mod1" }, "Escape", function(c) c.minimized = true end,
            { description = "minimize", group = "client" }),
        awful.key({ modkey }, "m", function(c) c.maximized = not c.maximized; c:raise() end,
            { description = "(un)maximize", group = "client" }),
        awful.key({ modkey, "Control" }, "m", function(c) c.maximized_vertical = not c.maximized_vertical; c:raise() end,
            { description = "(un)maximize vertically", group = "client" }),
        awful.key({ modkey, "Shift" }, "m", function(c) c.maximized_horizontal = not c.maximized_horizontal; c:raise() end,
            { description = "(un)maximize horizontally", group = "client" }),
    })
end)

-- Rules
-- Client rules are appended via signal. `rule`/`rule_any` matches client
-- properties; `properties` is the defaults table applied on match.
ruled.client.connect_signal("request::rules", function()
    -- All clients match this rule.
    ruled.client.append_rule {
        id         = "global",
        rule       = { },
        properties = {
            focus     = awful.client.focus.filter,
            raise     = true,
            screen    = awful.screen.preferred,
            placement = awful.placement.centered+awful.placement.no_offscreen, -- mutter center-new-windows
            size_hints_honor = false,  -- no gaps around terminals in tiled layouts
        }
    }

    -- Floating-only apps (small utilities, password managers, media viewers).
    -- Wayland app_id = desktop-file id; add new ones as literal ids here, they
    -- are escaped + anchored below (class values are Lua patterns).
    local floating_classes = {}
    for _, id in ipairs {
        -- utilities
        "org.gnome.Calculator", "gnome-calculator",
        "com.saivert.pwvucontrol", "org.pulseaudio.pavucontrol", "pavucontrol",
        "qt6ct",
        "com.github.mohelm97.screenrecorder",
        "com.gabm.satty", "org.satty.satty",
        "org.gnome.Zenity", "zenity",
        "gnome-disk-image-mounter", "gnome-disk-image-writer",
        "org.gnome.Shell.Extensions.GSConnect.Preferences",
        "Blueman-manager", "blueman-manager", "Gpick", "gpick",
        -- password managers
        "org.keepassxc.KeePassXC", "keepassxc", "KeePassXC",
        "1Password", "1password", "com.onepassword.OnePassword",
        "bitwarden", "Bitwarden", "com.bitwarden.desktop",
        -- media viewers
        "org.gnome.eog", "eog", "org.gnome.Loupe",
        "mpv", "vlc", "org.videolan.VLC",
    } do
        floating_classes[#floating_classes + 1] = "^" .. id:gsub("%p", "%%%0") .. "$"
    end
    ruled.client.append_rule {
        id       = "floating",
        rule_any = {
            instance = { "pinentry" },
            class    = floating_classes,
            role     = { "pop-up" },
        },
        properties = { floating = true }
    }

    -- Startup splashes: float centred, never tile (DBeaver's is class "java",
    -- title "Dbeaver"; Lens's "Loading" is a dialog and floats already).
    ruled.client.append_rule {
        id         = "splash",
        rule_any   = { type = { "splash" } },
        properties = { floating = true, skip_taskbar = true, placement = awful.placement.centered },
    }
    ruled.client.append_rule {
        id         = "splash-dbeaver",
        rule       = { class = "^java$", name = "^[Dd][Bb]eaver$" },
        properties = { floating = true, skip_taskbar = true, placement = awful.placement.centered },
    }

    -- Worker's copy/move progress window ("Copy (37 %)") is a normal window
    -- without a parent, so it would tile: always float it, centred.
    for _, op in ipairs { "Copy", "Move" } do
        for i, pat in ipairs { "^" .. op .. "$", "^" .. op .. " %(" } do
            ruled.client.append_rule {
                id         = "worker-progress-" .. op:lower() .. "-" .. i,
                rule       = { class = "^Worker$", name = pat },
                properties = { floating = true, placement = awful.placement.centered },
            }
        end
    end

    -- Volume mixer (opened from the bar volume number): above everything.
    ruled.client.append_rule {
        id         = "mixer",
        rule_any   = { class = { "^com%.saivert%.pwvucontrol$", "^org%.pulseaudio%.pavucontrol$", "^pavucontrol$" } },
        properties = { floating = true, ontop = true, raise = true },
    }

    -- Gallean saves "fullscreen" but its (XWayland) window still opens as a
    -- normal tile: open it fullscreen here. F11 toggles.
    ruled.client.append_rule {
        id         = "gallean-fullscreen",
        rule       = { class = "^Gallean$", type = "normal" },
        properties = { fullscreen = true },
    }

    -- Screenshot editor's capture overlay: must cover the whole output (incl.
    -- the bar), sit above everything and follow you across workspaces;
    -- otherwise it lands at the workarea (y=26) and selections are offset.
    local SHOT_CLASS = "^" .. "flame" .. "shot" .. "$"
    ruled.client.append_rule {
        id         = "screenshot-overlay",
        -- only the overlay itself (its title is the app name): the save dialog
        -- and the settings window share the class and must stay normal windows
        rule       = { class = SHOT_CLASS, name = SHOT_CLASS },
        properties = {
            floating = true, fullscreen = true, ontop = true, sticky = true,
            border_width = 0, titlebars_enabled = false,
            skip_taskbar = true, size_hints_honor = false,
            placement = function(c) c:geometry(c.screen.geometry) end,
        },
        callback = function(c)
            -- re-pin after fullscreen/placement logic runs and keep it topmost
            local function pin()
                if not c.valid then return end
                c:geometry(c.screen.geometry)
                c.ontop = true
                c:raise()
            end
            _G.shot_overlay = c
            -- banners are compositor popups above any client: hide the ones on
            -- screen until the overlay closes
            c._hidden_banners = {}
            for box in pairs(_G.banner_boxes or {}) do
                if box.visible then
                    box.visible = false
                    table.insert(c._hidden_banners, box)
                end
            end
            c:activate { context = "screenshot", raise = true }
            gears.timer.delayed_call(pin)
            c:connect_signal("property::geometry", function()
                local g, sg = c:geometry(), c.screen.geometry
                if g.x ~= sg.x or g.y ~= sg.y or g.width ~= sg.width or g.height ~= sg.height then
                    pin()
                end
            end)
        end,
    }

    -- File dialogs remember a near-fullscreen size: shrink those, then centre
    -- and focus (the overlay that had the focus is gone by now).
    local function dialog_fit(c)
        local wa = c.screen.workarea
        if c.width > wa.width * 0.8 or c.height > wa.height * 0.8 then
            c:geometry { width = math.floor(wa.width * 0.6), height = math.floor(wa.height * 0.65) }
        end
        awful.placement.centered(c, { honor_workarea = true })
        c:activate { context = "dialog", raise = true }
    end

    -- Its other windows (save dialog, settings): float centred.
    ruled.client.append_rule {
        id         = "screenshot-dialogs",
        rule       = { class = SHOT_CLASS },
        except     = { name = SHOT_CLASS },
        properties = { floating = true, ontop = true },
        callback   = dialog_fit,
    }
    -- "Save as" through the portal (see the Shift+Print binding): float too.
    ruled.client.append_rule {
        id         = "portal-dialogs",
        rule       = { class = "^xdg%-desktop%-portal%-gtk$" },
        properties = { floating = true, ontop = true },
        callback   = dialog_fit,
    }

    -- Telegram draws its own file dialogs: normal, parentless windows of class
    -- "Telegram" (its real windows are org.telegram.desktop).
    ruled.client.append_rule {
        id         = "telegram-file-dialogs",
        rule       = { class = "^Telegram$", type = "normal" },
        properties = { floating = true, ontop = true },
        callback   = dialog_fit,
    }

    -- While the overlay is up, anything else raised, mapped or made ontop is
    -- pushed back under it.
    do
        local function reassert()
            local fc = _G.shot_overlay
            if fc and fc.valid then
                gears.timer.delayed_call(function()
                    if fc.valid then fc.ontop = true; fc:raise() end
                end)
            end
        end
        client.connect_signal("raised", function(c) if c ~= _G.shot_overlay then reassert() end end)
        client.connect_signal("request::manage", function(c) if c ~= _G.shot_overlay then reassert() end end)
        client.connect_signal("property::ontop", function(c) if c ~= _G.shot_overlay then reassert() end end)
        client.connect_signal("request::unmanage", function(c)
            if c == _G.shot_overlay then
                _G.shot_overlay = nil
                for _, box in ipairs(c._hidden_banners or {}) do
                    local bn = box._private and box._private.notification
                        and box._private.notification[1]
                    if bn and not bn._private.is_destroyed then box.visible = true end
                end
            end
        end)
    end

    -- Password managers: always above other windows (incl. 1Password Quick Access).
    ruled.client.append_rule {
        id         = "passwords",
        rule_any   = { class = { "^org%.keepassxc%.KeePassXC$", "^keepassxc$", "^KeePassXC$",
                                 "^1Password$", "^1password$", "^com%.onepassword%.OnePassword$",
                                 "^[Bb]itwarden$", "^com%.bitwarden%.desktop$" } },
        properties = { floating = true, ontop = true },
    }

    -- Firefox utility windows (profile chooser, Library) are type=normal, so
    -- they'd tile full-size: float + centre them. One `rule` per title:
    -- gears.matcher ORs `rule` with `rule_any`, so they can't be combined.
    local function ff_utility_size(c)
        -- a sane dialog size (it arrives screen-sized from tiling), centred
        local wa, h = c.screen.workarea, c.size_hints or {}
        c:geometry {
            width  = math.max(h.min_width or 0, math.floor(wa.width * 0.45)),
            height = math.max(h.min_height or 0, math.floor(wa.height * 0.5)),
        }
        awful.placement.centered(c, { honor_workarea = true })
        c._ff_utility = true   -- the same window may turn into the browser
    end
    for i, title in ipairs { "Choose User Profile", "^Library$" } do
        ruled.client.append_rule {
            id         = "firefox-utility-" .. i,
            rule       = { class = "^firefox", name = title },
            properties = { floating = true },
            callback   = ff_utility_size,
        }
    end

    -- Slack: the main window stays normal (tiled); huddles and other pop-out
    -- windows float. All share app_id "slack", so: a Slack window that opens
    -- while another one exists and isn't titled "[Main]" floats. The main
    -- window shows "[Main]" in its title once secondary windows exist.
    ruled.client.append_rule {
        id       = "slack-secondary",
        rule     = { class = "^slack$" },
        callback = function(c)
            local is_main = (c.name or ""):find("[Main]", 1, true) ~= nil
            local others = false
            for _, o in ipairs(client.get()) do
                if o ~= c and o.valid and o.class == "slack" then others = true; break end
            end
            if others and not is_main then
                c.floating = true
                awful.placement.centered(c, { honor_workarea = true })
            else
                c.floating = false
            end
        end,
    }
    -- titles change after mapping: a window that becomes "[Main]" is tiled
    client.connect_signal("property::name", function(c)
        if c.class == "slack" and c.floating and (c.name or ""):find("[Main]", 1, true) then
            c.floating = false
        end
    end)

    -- Telegram: only the photo/video viewer floats, not the chat window.
    ruled.client.append_rule {
        id         = "telegram-media",
        rule       = { class = "^org%.telegram%.desktop$", name = "^Media viewer$" },
        properties = { floating = true },
    }

    -- Telegram call windows (1:1 incoming/outgoing + group/video chats): float,
    -- on top and on every workspace, so a ringing call is never hidden on "im".
    -- Their title is just the contact/chat name (same as the main window's), so
    -- tell them apart by the minimum-size aspect tdesktop sets: call panels
    -- 380x520 (group stream 240x160) vs main window 380x480 (scaled alike).
    do
        local CALL_ASPECTS = { 520 / 380, 160 / 240 }
        local function is_tg_call(c)
            if c.class ~= "org.telegram.desktop" or c.name == "Media viewer" then return false end
            local h = c.size_hints or {}
            local w, ht = h.min_width, h.min_height
            if not (w and ht and w > 0) then return false end
            for _, a in ipairs(CALL_ASPECTS) do
                if math.abs(ht / w - a) < 0.03 then return true end
            end
            return false
        end
        local function make_call(c)
            if c._tg_call or not c.valid or not is_tg_call(c) then return end
            c._tg_call = true
            c.floating, c.ontop, c.sticky = true, true, true
            awful.placement.centered(c, { honor_workarea = true })
            c:raise()
        end
        _G.tg_make_call = make_call
        ruled.client.append_rule {
            id       = "telegram-call",
            rule     = { class = "^org%.telegram%.desktop$" },
            callback = function(c)
                make_call(c)
                -- min size can arrive with a later commit: check once more
                gears.timer.start_new(0.5, function() make_call(c) end)
            end,
        }
    end

    -- Terminals: always floating + on top (Mod4+f / Mod4+t still toggle per window).
    -- class values are Lua patterns, so escape and anchor the literal app_ids.
    local terminal_classes = {}
    for _, id in ipairs {
        "tilix", "com.gexperts.Tilix",
        "gnome-terminal-server", "Gnome-terminal", "org.gnome.Terminal",
        "org.gnome.Ptyxis", "Terminator", "terminator",
        "kitty", "Alacritty", "foot", "footclient",
        "org.wezfurlong.wezterm", "com.mitchellh.ghostty",
    } do
        terminal_classes[#terminal_classes + 1] = "^" .. id:gsub("%p", "%%%0") .. "$"
    end
    ruled.client.append_rule {
        id         = "terminals",
        rule_any   = { class = terminal_classes },
        properties = { floating = true, ontop = true },
    }

    -- Route nested wlroots compositors (e.g. headful integration tests) to the
    -- media tag so they don't steal focus from the active session.
    ruled.client.append_rule {
        id         = "wlroots-tests",
        rule       = { class = "wlroots" },
        properties = { tag = "media", switchtotag = false, focus = false },
    }

    -- Titlebars on normal clients and dialogs
    ruled.client.append_rule {
        id         = "titlebars",
        rule_any   = { type = { "normal", "dialog" } },
        properties = { titlebars_enabled = false } -- like no-title-bar ext; apps keep CSD
    }
end)

-- Notifications
-- Notification rules use the same append-via-signal pattern as client rules.
-- Match on app_name/title/urgency/category, set bg/fg/timeout/ignore/etc.
ruled.notification.connect_signal('request::rules', function()
    ruled.notification.append_rule {
        rule       = { },
        properties = {
            screen           = awful.screen.preferred,
            implicit_timeout = 5,
            position         = "top_middle",
        }
    }
end)

-- Popup look: gruvbox, rounded, fixed width, top centre below the bar.
beautiful.notification_border_width = dpi(2)
beautiful.notification_border_color = require("ui").C.accent
beautiful.notification_bg           = beautiful.bg_normal
beautiful.notification_fg           = beautiful.fg_normal
beautiful.notification_shape        = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end
beautiful.notification_margin       = dpi(12)
beautiful.notification_spacing      = dpi(8)
beautiful.notification_max_width    = dpi(380)
beautiful.notification_min_width    = dpi(380)
beautiful.notification_icon_size    = dpi(48)
naughty.config.padding              = dpi(10)

-- Stack width comes from notification_width (box.lua), NOT min/max_width.
beautiful.notification_width        = dpi(380)

-- Custom template: body text goes through textutil.softbreak (Clay wraps only
-- at spaces, so long URLs/paths widened the content past the box and got
-- clipped). Body truncated to ~8 lines / 500 chars instead of a height
-- constraint (Clay squeezes content over the title rather than clipping);
-- full text stays in the bell history.
local softbreak = require("textutil").softbreak
local truncate  = require("textutil").truncate
local as_markup = require("textutil").as_markup   -- "<http://...>" isn't a tag: escape, then softbreak sees it
-- Body and title both go through softbreak + truncate: an unbreakable token
-- in the TITLE widened the whole content past the box just like the body.
local function notif_text(field, max_lines, max_chars)
    return function()
        local tb = wibox.widget.textbox()
        tb:set_font(beautiful.notification_font)
        tb:set_wrap("word")
        tb:set_ellipsize("none")   -- textbox default is "end": no wrapping at all
        local cur
        local function refresh()
            local n = cur and cur[1]
            local m = truncate(as_markup(n and n[field] or ""), max_lines, max_chars)
            m = softbreak(m)
            if not tb:set_markup_silently(m) then tb:set_text(m) end
        end
        function tb:set_notification(n)
            if cur and cur[1] then cur[1]:disconnect_signal("property::" .. field, refresh) end
            cur = setmetatable({ n }, { __mode = "v" })
            n:connect_signal("property::" .. field, refresh)
            refresh()
        end
        return tb
    end
end
local notif_title = notif_text("title", 2, 120)
local notif_body  = notif_text("message", 8, 500)

local notif_template = {
    {
        {
            {
                {
                    naughty.widget.icon,
                    {
                        { widget = notif_title },
                        { widget = notif_body },
                        spacing = dpi(4),
                        layout  = wibox.layout.fixed.vertical,
                    },
                    fill_space = true,
                    spacing    = dpi(8),
                    layout     = wibox.layout.fixed.horizontal,
                },
                -- buttons with visible edges: the default ones have a blank,
                -- clickable icon area (a click "between" two hit the right one)
                {
                    base_layout = wibox.widget {
                        spacing = dpi(8),
                        layout  = wibox.layout.fixed.horizontal,
                    },
                    widget_template = {
                        {
                            { id = "text_role", widget = wibox.widget.textbox },
                            left = dpi(12), right = dpi(12), top = dpi(4), bottom = dpi(4),
                            widget = wibox.container.margin,
                        },
                        bg     = require("ui").C.bg1,
                        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(5)) end,
                        widget = wibox.container.background,
                    },
                    style  = { underline_normal = false, underline_selected = false },
                    widget = naughty.list.actions,
                },
                spacing = dpi(10),
                layout  = wibox.layout.fixed.vertical,
            },
            margins = beautiful.notification_margin,
            widget  = wibox.container.margin,
        },
        id     = "background_role",
        widget = naughty.container.background,
    },
    strategy = "max",
    width    = dpi(380),
    widget   = wibox.container.constraint,
}

naughty.connect_signal("request::display", function(n)
    -- no banners over the screenshot overlay (still kept in the panel history)
    if _G.shot_overlay and _G.shot_overlay.valid then return end
    -- nor over the open clock panel: the notification lands in its list instead
    if barwidgets.center_open() then return end
    local box = naughty.layout.box { notification = n, widget_template = notif_template }
    _G.banner_boxes = _G.banner_boxes or setmetatable({}, { __mode = "k" })
    _G.banner_boxes[box] = true
    -- left click: open the app (default action + run-or-raise); right: dismiss
    box:buttons {
        awful.button({}, 1, function() barwidgets.open_notification(n) end),
        awful.button({}, 3, function()
            n:destroy(naughty.notification_closed_reason.silent)
        end),
    }
end)

-- Firefox may set the title after mapping: re-run rules for its windows
-- whose title changes within their first 2 seconds.
client.connect_signal("request::manage", function(c) c._born_at = os.time() end)
local function ff_utility_title(name)
    name = name or ""
    return name:find("Choose User Profile", 1, true) ~= nil or name == "Library"
end
client.connect_signal("property::name", function(c)
    if not (c.class or ""):lower():match("^firefox") then return end
    if c._ff_utility then
        -- the profile chooser becomes the main browser window (same surface,
        -- new title): put it back into tiling
        if not ff_utility_title(c.name) then
            c._ff_utility = nil
            c.floating = false
            c.maximized = false   -- stale dialog-size geometry otherwise sticks
        end
    elseif c._born_at and os.time() - c._born_at <= 2 and ff_utility_title(c.name) then
        ruled.client.apply(c)
    end
end)

-- Sloppy focus (focus follows mouse)
client.connect_signal("mouse::enter", function(c)
    if require("appswitch").switching then return end   -- Win+Tab picks the focus
    if require("mousewarp").holding() then return end   -- launcher, clipboard, quick-asks keep the focus
    c:activate { context = "mouse_enter", raise = false }
end)
