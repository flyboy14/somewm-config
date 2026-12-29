-- GSConnect (KDE Connect protocol) without GNOME Shell: starts the GSConnect
-- service on login and shows a phone icon in the bar.
--   local gsc = require("gsconnect")
--   gsc.setup()          -- autostart the service + polling
--   gsc.widget()         -- bar widget
-- Icon: normal = phone connected (+ battery %), dim = paired but offline,
-- hidden = no paired device. Click: device menu (ring, ping, send files,
-- clipboard, remote keyboard, settings). Remote mouse/keyboard FROM the phone
-- goes through remotedesktop.lua (Mutter RemoteDesktop API stand-in).
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi
local P         = require("ui").C

local M = {}

local BUS  = "org.gnome.Shell.Extensions.GSConnect"
local ROOT = "/org/gnome/Shell/Extensions/GSConnect"
local EXT  = os.getenv("HOME") .. "/.local/share/gnome-shell/extensions/gsconnect@andyholmes.github.io"
local cfg  = { poll = 15 }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(color, file)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. (file or "phone.svg")), color)
end
-- charging = bolt drawn inside the phone outline (same idea as battery.lua)
local I = { on = icon(P.fg), off = icon(P.dim), charging = icon(P.fg, "phone-charging.svg") }

-- devices: { path, name, connected, paired, battery = { level, charging } }
local devices, widgets = {}, {}

-- one line per device: path \t name \t connected \t paired
local LIST_CMD = [[busctl --user call ]] .. BUS .. " " .. ROOT .. [[ org.freedesktop.DBus.ObjectManager GetManagedObjects --json=short 2>/dev/null | jq -r '.data[0] | to_entries[] | select(.value["org.gnome.Shell.Extensions.GSConnect.Device"]) | .value["org.gnome.Shell.Extensions.GSConnect.Device"] as $d | [.key, $d.Name.data, ($d.Connected.data|tostring), ($d.Paired.data|tostring)] | @tsv']]
local function battery_cmd(path)
    return "busctl --user call " .. BUS .. " " .. path ..
        [[ org.gtk.Actions Describe s battery --json=short 2>/dev/null | jq -r '.data[0][2][0].data | "\(.[0])\t\(.[2])"']]
end

local function primary()
    -- the connected device, else any paired one
    local best
    for _, d in ipairs(devices) do
        if d.connected then return d end
        if d.paired and not best then best = d end
    end
    return best
end

local function render()
    local d = primary()
    for _, w in ipairs(widgets) do
        w.visible = d ~= nil
        if d then
            local b = d.connected and d.battery
            w.img.image = not d.connected and I.off
                or (b and b.charging and I.charging) or I.on
            if b and b.level and b.level >= 0 then
                local col = (b.level <= 20 and not b.charging) and P.red or P.dim
                w.txt.markup = string.format('<span foreground="%s">%d%%</span>', col, b.level)
                w.txt.visible = true
            else
                w.txt.visible = false
            end
        end
    end
end

function M.refresh()
    awful.spawn.easy_async_with_shell(LIST_CMD, function(out)
        local list = {}
        for line in out:gmatch("[^\n]+") do
            local path, name, conn, paired = line:match("^([^\t]+)\t([^\t]*)\t(%a+)\t(%a+)$")
            if path then
                list[#list + 1] = { path = path, name = name, connected = conn == "true", paired = paired == "true" }
            end
        end
        -- keep the last known battery between polls
        local old = {}
        for _, d in ipairs(devices) do old[d.path] = d.battery end
        for _, d in ipairs(list) do d.battery = old[d.path] end
        devices = list
        render()
        for _, d in ipairs(devices) do
            if d.connected then
                awful.spawn.easy_async_with_shell(battery_cmd(d.path), function(b)
                    local charging, level = b:match("^(%a+)\t(%-?%d+)")
                    if level then
                        d.battery = { level = tonumber(level), charging = charging == "true" }
                        render()
                    end
                end)
            end
        end
    end)
end

-- org.gtk.Actions.Activate on a device (no parameter)
local function action(d, name)
    awful.spawn({ "busctl", "--user", "call", BUS, d.path, "org.gtk.Actions", "Activate",
        "sava{sv}", name, "0", "0" }, false)
end

local function daemon_action(name)
    awful.spawn({ "busctl", "--user", "call", BUS, ROOT, "org.gtk.Actions", "Activate",
        "sava{sv}", name, "0", "0" }, false)
end

local menu
local function show_menu()
    if menu and menu.wibox.visible then menu:hide(); menu = nil; return end
    local items = {}
    local any = false
    for _, d in ipairs(devices) do
        if d.connected then
            any = true
            items[#items + 1] = { "● " .. d.name .. (d.battery and d.battery.level >= 0
                and string.format("  %d%%", d.battery.level) or ""), function() end }
            items[#items + 1] = { "    Ring phone",          function() action(d, "ring") end }
            items[#items + 1] = { "    Send files…",         function() action(d, "share") end }
            items[#items + 1] = { "    Send clipboard",      function() action(d, "clipboardPush") end }
            items[#items + 1] = { "    Get phone clipboard", function() action(d, "clipboardPull") end }
        end
    end
    if not any then
        local d = primary()
        items[#items + 1] = { d and ("○ " .. d.name .. " (offline)") or "No paired device", function() end }
    end
    items[#items + 1] = { "Reconnect / discover", function()
        daemon_action("refresh")
        gears.timer.start_new(3, function() M.refresh(); return false end)
    end }
    items[#items + 1] = { "GSConnect settings…", function() awful.spawn(EXT .. "/gsconnect-preferences") end }
    menu = require("ui").track(awful.menu { items = items, theme = { width = dpi(240) } }, "gsconnect")
    menu:show()
end
M.menu = show_menu

function M.widget()
    local img = wibox.widget { widget = wibox.widget.imagebox, resize = true,
        forced_width = dpi(16), forced_height = dpi(16) }
    local txt = wibox.widget { widget = wibox.widget.textbox, valign = "center", visible = false }
    local w = wibox.widget {
        {
            { img, top = dpi(5), bottom = dpi(5), widget = wibox.container.margin },
            txt,
            spacing = dpi(2),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(3), right = dpi(3),
        widget = wibox.container.margin,
    }
    w.img, w.txt = img, txt
    w.visible = false
    widgets[#widgets + 1] = w
    w:buttons { awful.button({}, 1, show_menu), awful.button({}, 3, show_menu) }
    awful.tooltip {
        objects = { w },
        timer_function = function()
            local d = primary()
            if not d then return "GSConnect: no paired device" end
            if not d.connected then return d.name .. ": offline" end
            local b = d.battery
            return string.format("%s: connected%s",
                d.name, b and b.level >= 0 and string.format("\nBattery %d%%%s", b.level,
                    b.charging and " (charging)" or "") or "")
        end,
    }
    render()
    return w
end

---------------------------------------------------------------- clipboard
-- org.gnome.Shell.Extensions.GSConnect.Clipboard, which GSConnect's clipboard
-- plugin talks to (GNOME Shell normally provides it): text via wl-paste /
-- wl-copy, OwnerChange on every clipboard change (wl-paste --watch).
-- Passwords never leave for the phone: password managers (1Password, KeePassXC)
-- tag what they copy with the x-kde-passwordManagerHint type. Such a clipboard
-- is reported as copied files, which GSConnect skips, and its text is refused.
local CB_NAME = "org.gnome.Shell.Extensions.GSConnect.Clipboard"
local CB_PATH = "/org/gnome/Shell/Extensions/GSConnect/Clipboard"
local CB_XML = [[
<node><interface name="org.gnome.Shell.Extensions.GSConnect.Clipboard">
  <method name="GetMimetypes"><arg direction="out" type="as"/></method>
  <method name="GetText"><arg direction="out" type="s"/></method>
  <method name="SetText"><arg direction="in" type="s"/></method>
  <signal name="OwnerChange"/>
</interface></node>]]

local cb_started = false
function M.clipboard_service()
    if cb_started then return end
    cb_started = true
    local lgi = require("lgi")
    local Gio, GLib, GObject = lgi.Gio, lgi.GLib, lgi.GObject
    local iface = Gio.DBusNodeInfo.new_for_xml(CB_XML):lookup_interface(CB_NAME)
    local conn, reg, watcher_pid, dying

    local function fail(inv, msg)
        inv:return_error_literal(Gio.dbus_error_quark(), Gio.DBusError.FAILED, msg)
    end
    local function method(_, _, _, _, name, params, inv)
        if name == "GetMimetypes" then
            awful.spawn.easy_async({ "wl-paste", "--list-types" }, function(out)
                local t = {}
                for l in out:gmatch("[^\n]+") do t[#t + 1] = l end
                if out:lower():find("passwordmanagerhint", 1, true) then t = { "text/uri-list" } end
                inv:return_value(GLib.Variant("(as)", { t }))
            end)
        elseif name == "GetText" then
            -- awful.spawn re-joins output by lines (adding a final newline),
            -- so end the text with a marker and cut there: exact content.
            -- Checked before and after the read: the clipboard can change between.
            awful.spawn.easy_async({ "sh", "-c", [[
                secret() { wl-paste --list-types | grep -qi passwordManagerHint; }
                secret && exit 3
                wl-paste --no-newline --type text || exit 1
                secret && exit 3
                printf '\036']] },
                function(out, _, _, code)
                    local text = code == 0 and out:match("^(.*)\030\n?$")
                    if text then inv:return_value(GLib.Variant("(s)", { text }))
                    else fail(inv, "no text in clipboard") end
                end)
        elseif name == "SetText" then
            local text = params.value[1]
            awful.spawn({ "wl-copy", "--", text }, false)
            inv:return_value(GLib.Variant("()"))
        else
            fail(inv, "unknown method")
        end
    end

    local function start_watcher()
        watcher_pid = awful.spawn.with_line_callback({ "wl-paste", "--watch", "echo", "x" }, {
            stdout = function()
                if conn then
                    pcall(function() conn:emit_signal(nil, CB_PATH, CB_NAME, "OwnerChange", nil) end)
                end
            end,
            exit = function()
                watcher_pid = nil
                if not dying then gears.timer.start_new(5, function() start_watcher(); return false end) end
            end,
        })
    end

    local own = Gio.bus_own_name(Gio.BusType.SESSION, CB_NAME, Gio.BusNameOwnerFlags.NONE,
        GObject.Closure(function(c)
            conn = c
            reg = conn:register_object(CB_PATH, iface, GObject.Closure(method),
                GObject.Closure(function() end), GObject.Closure(function() end))
        end),
        GObject.Closure(function() end), GObject.Closure(function() end))
    start_watcher()
    awesome.connect_signal("exit", function()
        dying = true
        if type(watcher_pid) == "number" then awesome.kill(watcher_pid, 15) end
        if conn and reg then pcall(function() conn:unregister_object(reg) end) end
        pcall(Gio.bus_unown_name, own)
        conn, reg = nil, nil
    end)
end

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if started then return end
    started = true
    -- GSConnect patches, re-applied after extension updates (originals kept
    -- as *.orig); if one had to be applied the running service restarts.
    --  * plugins/mousepad.js: without GNOME Shell it uses ydotool and sends
    --    special keys/modifiers as evdev codes; make it take the GNOME path
    --    (Mutter API keysyms) that remotedesktop.lua serves.
    --  * init.js: its own non-GNOME clipboard bridge is broken (crashes and
    --    leaks a wl-paste); M.clipboard_service() below replaces it.
    --  * components/pulseaudio.js: volume control needs GNOME Shell's private Gvc
    --    library; load a copy from ~/.local/lib/gsconnect-gvc (Gvc-1.0.typelib +
    --    libgvc.so out of the gnome-shell package). Without it: no volume control.
    local shq = require("ui").shq
    local function patch(file, marker, sed)
        local f = shq(EXT .. "/" .. file)
        return "if grep -q " .. shq(marker) .. " " .. f .. "; then [ -e " .. f .. ".orig ] || cp " ..
            f .. " " .. f .. ".orig; sed -i " .. shq(sed) .. " " .. f .. " && echo patched; fi; "
    end
    local PATCH = patch("service/plugins/mousepad.js", "!globalThis.HAVE_GNOME",
                        "s/!globalThis\\.HAVE_GNOME/false/g") ..
                  patch("service/init.js", "^    watchService();",
                        "s|^    watchService();|    // watchService(); -- somewm serves the clipboard|") ..
                  patch("service/components/pulseaudio.js", "Config.GNOME_SHELL_LIBDIR, 'gnome-shell'",
                        "s|Config.GNOME_SHELL_LIBDIR, 'gnome-shell'|GLib.get_home_dir(), '.local/lib/gsconnect-gvc'|")
    M.clipboard_service()
    awful.spawn.easy_async_with_shell(PATCH, function(out)
        if out:find("patched") then
            -- an already-running daemon still has the old code loaded
            awful.spawn.easy_async({ "busctl", "--user", "call", BUS, ROOT, "org.gtk.Actions", "Activate",
                "sava{sv}", "quit", "0", "0" }, function()
                gears.timer.start_new(1, function()
                    awful.spawn({ "gapplication", "launch", BUS }, false); return false
                end)
            end)
        else
            -- autostart: activating the app is a no-op when it already runs
            awful.spawn({ "gapplication", "launch", BUS }, false)
        end
    end)
    gears.timer { timeout = cfg.poll, autostart = true, call_now = false, callback = M.refresh }
    gears.timer.start_new(3, function() M.refresh(); return false end)
end

return M
