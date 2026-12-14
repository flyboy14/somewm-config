-- Wi-Fi + Bluetooth status icons for the top bar (left of the tray).
--   local netw = require("netwidgets")
--   netw.setup { terminal = "tilix" }
--   netw.wifi(), netw.bluetooth()      -- widgets
-- Wi-Fi via nmcli (no polkit agent needed: network-control=yes).
-- Bluetooth via BlueZ D-Bus (busctl + jq); bluetoothctl is not installed.
-- Wi-Fi: left click menu, right click rescan.  BT: left click power toggle, right click menu.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    fg   = P.fg,
    dim  = P.dim,
    blue = P.blue,   -- gruvbox blue: BT device connected
    red  = P.red,
}
local cfg = { terminal = "xterm", poll = 5 }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end
local I = {
    wifi = { [0] = icon("wifi-0", C.fg), icon("wifi-1", C.fg), icon("wifi-2", C.fg), icon("wifi-3", C.fg) },
    wifi_disc = icon("wifi-0", C.dim),
    wifi_off  = icon("wifi-off", C.dim),
    bt        = icon("bt", C.fg),
    bt_conn   = icon("bt-connected", C.blue),
    bt_off    = icon("bt-off", C.dim),
}

local sh_quote = require("ui").shq
local function notify(title, text)
    naughty.notification { title = title, text = text, timeout = 4 }
end

local function make_icon()
    local img = wibox.widget { widget = wibox.widget.imagebox, resize = true,
        forced_width = dpi(16), forced_height = dpi(16) }
    local w = wibox.widget { img, left = dpi(3), right = dpi(3), top = dpi(5), bottom = dpi(5),
        widget = wibox.container.margin }
    w.img = img
    return w
end

------------------------------------------------------------------------ Wi-Fi
local wifi = { widgets = setmetatable({}, { __mode = "k" }), enabled = true, ssid = nil, signal = 0, security = "",
               device = nil, state = nil, ip = nil }

local WIFI_STATE_CMD = [[
printf 'G\t%s\n' "$(nmcli -t -f WIFI g)"
dev=$(nmcli -t -f DEVICE,TYPE dev | awk -F: '$2=="wifi"{print $1; exit}')
[ -n "$dev" ] && printf 'D\t%s\t%s\n' "$dev" "$(nmcli -g GENERAL.STATE dev show "$dev")"
[ -n "$dev" ] && ip -4 -br addr show dev "$dev" | awk '{print "I\t"$3}'
nmcli -t -f IN-USE,SIGNAL,SECURITY,SSID dev wifi list --rescan no | sed -n 's/^\*:/A\t/p' | head -1
]]

local function wifi_render()
    local img
    if not wifi.enabled then img = I.wifi_off
    elseif not wifi.ssid then img = I.wifi_disc
    else
        local s = wifi.signal
        img = I.wifi[s >= 67 and 3 or s >= 34 and 2 or s >= 10 and 1 or 0]
    end
    for w in pairs(wifi.widgets) do w.img.image = img end
end

function M.wifi_refresh()
    awful.spawn.easy_async_with_shell(WIFI_STATE_CMD, function(out)
        wifi.ssid, wifi.ip, wifi.device, wifi.state = nil, nil, nil, nil
        for line in out:gmatch("[^\n]+") do
            local k, rest = line:match("^(%u)\t(.*)$")
            if k == "G" then wifi.enabled = rest == "enabled"
            elseif k == "D" then wifi.device, wifi.state = rest:match("^([^\t]*)\t(.*)$")
            elseif k == "I" then wifi.ip = rest
            elseif k == "A" then
                local sig, sec, ssid = rest:match("^(%d+):([^:]*):(.*)$")
                if ssid then
                    wifi.signal, wifi.security, wifi.ssid = tonumber(sig) or 0, sec, ssid:gsub("\\:", ":")
                end
            end
        end
        wifi_render()
    end)
end

local function wifi_set_radio(on)
    awful.spawn.easy_async({ "nmcli", "radio", "wifi", on and "on" or "off" }, function()
        gears.timer.start_new(1, function() M.wifi_refresh() end)
    end)
end

local function wifi_connect(net, known)
    local cmd
    if known then
        cmd = { "nmcli", "-w", "30", "con", "up", "id", known }
    elseif net.security == "" or net.security == "--" then
        cmd = { "nmcli", "-w", "30", "dev", "wifi", "connect", net.ssid }
    else
        -- unknown secured network: nmtui asks for the password
        awful.spawn(cfg.terminal .. " -e " .. sh_quote("nmtui-connect " .. sh_quote(net.ssid)))
        return
    end
    notify("Wi-Fi", "Connecting to " .. net.ssid .. "…")
    awful.spawn.easy_async(cmd, function(stdout, stderr, _, code)
        if code ~= 0 then notify("Wi-Fi: connection failed", (stderr ~= "" and stderr or stdout):gsub("%s+$", "")) end
        M.wifi_refresh()
    end)
end

-- Saved Wi-Fi profiles: ssid -> profile name (profile names may differ from SSIDs)
local KNOWN_CMD = [[
nmcli -t -f NAME,TYPE con show | while IFS= read -r l; do
  t=${l##*:}; n=${l%:*}
  [ "$t" = 802-11-wireless ] && printf '%s\t%s\n' "$(nmcli -g 802-11-wireless.ssid con show "${n//\\:/:}")" "${n//\\:/:}"
done
]]
-- cached scan (a forced rescan takes ~4s); the menu kicks a background rescan
local SCAN_CMD = "nmcli -t -f IN-USE,SIGNAL,SECURITY,SSID dev wifi list --rescan no"

local wifi_menu
local function wifi_show_menu()
    if wifi_menu then wifi_menu:hide(); wifi_menu = nil; return end
    local loading = require("ui").track(awful.menu { items = { { "Loading…", function() end } }, theme = { width = dpi(260) } }, "wifi")
    loading:show()
    if wifi.enabled then awful.spawn({ "nmcli", "dev", "wifi", "rescan" }, false) end
    awful.spawn.easy_async_with_shell(KNOWN_CMD .. "echo ---\n" .. (wifi.enabled and SCAN_CMD or "true"), function(out)
        loading:hide()
        local known, nets, seen, in_scan = {}, {}, {}, false
        for line in out:gmatch("[^\n]+") do
            if line == "---" then in_scan = true
            elseif not in_scan then
                local ssid, name = line:match("^(.-)\t(.*)$")
                if ssid and ssid ~= "" then known[ssid] = name end
            else
                local use, sig, sec, ssid = line:match("^(.):(%d+):([^:]*):(.*)$")
                ssid = ssid and ssid:gsub("\\:", ":")
                if ssid and ssid ~= "" then
                    local n = seen[ssid]
                    if not n then
                        n = { ssid = ssid, signal = 0, security = sec }
                        seen[ssid] = n; nets[#nets + 1] = n
                    end
                    n.signal = math.max(n.signal, tonumber(sig) or 0)
                    n.active = n.active or use == "*"
                end
            end
        end
        table.sort(nets, function(a, b)
            if a.active ~= b.active then return a.active end
            if (known[a.ssid] ~= nil) ~= (known[b.ssid] ~= nil) then return known[a.ssid] ~= nil end
            return a.signal > b.signal
        end)

        local items = {
            { wifi.enabled and "Turn Wi-Fi off" or "Turn Wi-Fi on", function() wifi_set_radio(not wifi.enabled) end },
        }
        if wifi.ssid then
            items[#items + 1] = { "Disconnect " .. wifi.ssid, function()
                awful.spawn.easy_async({ "nmcli", "dev", "disconnect", wifi.device or "wlan0" }, M.wifi_refresh)
            end }
        end
        for i = 1, math.min(#nets, 14) do
            local n = nets[i]
            -- no 🔒: colour emoji break the fg colour of the rest of the label
            local open = (n.security == "" or n.security == "--") and "  (open)" or ""
            local label = string.format("%s  %s  %d%%%s", n.active and "●" or (known[n.ssid] and "○" or "  "),
                n.ssid, n.signal, open)
            items[#items + 1] = { label, function()
                if not n.active then wifi_connect(n, known[n.ssid]) end
            end }
        end
        if wifi.enabled and #nets == 0 then items[#items + 1] = { "(no networks found)", function() end } end
        items[#items + 1] = { "Rescan", function()
            awful.spawn.easy_async({ "nmcli", "dev", "wifi", "rescan" }, function() end)
        end }
        items[#items + 1] = { "Network settings (nmtui)…", function() awful.spawn(cfg.terminal .. " -e nmtui") end }
        wifi_menu = require("ui").track(awful.menu { items = items, theme = { width = dpi(280) } }, "wifi")
        wifi_menu:connect_signal("property::visible", function(m) if not m.visible then wifi_menu = nil end end)
        wifi_menu:show()
    end)
end

function M.wifi()
    local w = make_icon()
    wifi.widgets[w] = true
    w:buttons {
        awful.button({}, 1, wifi_show_menu),
        awful.button({}, 3, function()
            awful.spawn.easy_async({ "nmcli", "dev", "wifi", "rescan" }, function() M.wifi_refresh() end)
        end),
    }
    awful.tooltip {
        objects = { w },
        timer_function = function()
            if not wifi.enabled then return "Wi-Fi off\n\nLeft click: menu" end
            if not wifi.ssid then return "Wi-Fi: not connected\n\nLeft click: networks" end
            return string.format("Wi-Fi  %s\nSignal %d%%\nSecure %s\nIP     %s\nDevice %s\n\nLeft click: networks   Right click: rescan",
                wifi.ssid, wifi.signal, wifi.security ~= "" and wifi.security or "open",
                wifi.ip or "—", wifi.device or "?")
        end,
    }
    wifi_render()
    return w
end

-------------------------------------------------------------------- Bluetooth
local bt = { widgets = setmetatable({}, { __mode = "k" }), adapter = nil, powered = false, devices = {} }

local BT_STATE_CMD = [[
busctl --json=short call org.bluez / org.freedesktop.DBus.ObjectManager GetManagedObjects 2>/dev/null | jq -r '.data[0] |
 (to_entries[] | select(.value["org.bluez.Adapter1"]) | "A\t\(.key)\t\(.value["org.bluez.Adapter1"].Powered.data)"),
 (to_entries[] | select(.value["org.bluez.Device1"].Paired.data) |
   "D\t\(.key)\t\(.value["org.bluez.Device1"].Connected.data)\t\(.value["org.bluez.Battery1"].Percentage.data // "")\t\(.value["org.bluez.Device1"].Alias.data)")'
]]

local function bt_connected()
    local list = {}
    for _, d in ipairs(bt.devices) do if d.connected then list[#list + 1] = d end end
    return list
end

local function bt_render()
    local img
    if not bt.adapter or not bt.powered then img = I.bt_off
    elseif #bt_connected() > 0 then img = I.bt_conn
    else img = I.bt end
    for w in pairs(bt.widgets) do
        w.img.image = img
        w.visible = bt.adapter ~= nil
    end
end

function M.bt_refresh()
    awful.spawn.easy_async_with_shell(BT_STATE_CMD, function(out)
        bt.adapter, bt.devices = nil, {}
        for line in out:gmatch("[^\n]+") do
            local f = {}
            for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
            if f[1] == "A" and not bt.adapter then
                bt.adapter, bt.powered = f[2], f[3] == "true"
            elseif f[1] == "D" then
                bt.devices[#bt.devices + 1] = { path = f[2], connected = f[3] == "true",
                    battery = tonumber(f[4]), name = f[5] or "?" }
            end
        end
        table.sort(bt.devices, function(a, b)
            if a.connected ~= b.connected then return a.connected end
            return a.name:lower() < b.name:lower()
        end)
        bt_render()
    end)
end

local function bt_set_power(on, done)
    if not bt.adapter then return end
    awful.spawn.easy_async({ "busctl", "set-property", "org.bluez", bt.adapter,
        "org.bluez.Adapter1", "Powered", "b", on and "true" or "false" }, function(_, err, _, code)
        if code ~= 0 then notify("Bluetooth", "Power toggle failed: " .. err) end
        M.bt_refresh()
        if done and code == 0 then done() end
    end)
end

local function bt_toggle_device(d)
    local function go()
        notify("Bluetooth", (d.connected and "Disconnecting " or "Connecting ") .. d.name .. "…")
        awful.spawn.easy_async({ "busctl", "--timeout=30", "call", "org.bluez", d.path, "org.bluez.Device1",
            d.connected and "Disconnect" or "Connect" }, function(_, err, _, code)
            if code ~= 0 then notify("Bluetooth: " .. d.name, err:gsub("%s+$", "")) end
            M.bt_refresh()
        end)
    end
    if bt.powered then go() else bt_set_power(true, function() gears.timer.start_new(1, function() go() end) end) end
end

local bt_menu
local function bt_show_menu()
    if bt_menu then bt_menu:hide(); bt_menu = nil; return end
    local items = {
        { bt.powered and "Turn Bluetooth off" or "Turn Bluetooth on", function() bt_set_power(not bt.powered) end },
    }
    for _, d in ipairs(bt.devices) do
        local label = (d.connected and "●  " or "○  ") .. d.name ..
            (d.battery and string.format("  %d%%", d.battery) or "")
        items[#items + 1] = { label, function() bt_toggle_device(d) end }
    end
    if #bt.devices == 0 then items[#items + 1] = { "(no paired devices)", function() end } end
    bt_menu = require("ui").track(awful.menu { items = items, theme = { width = dpi(260) } }, "bluetooth")
    bt_menu:connect_signal("property::visible", function(m) if not m.visible then bt_menu = nil end end)
    bt_menu:show()
end

function M.bluetooth()
    local w = make_icon()
    bt.widgets[w] = true
    w:buttons {
        awful.button({}, 3, bt_show_menu),
        awful.button({}, 1, function() bt_set_power(not bt.powered) end),
    }
    awful.tooltip {
        objects = { w },
        timer_function = function()
            if not bt.adapter then return "No Bluetooth adapter" end
            if not bt.powered then return "Bluetooth off\n\nLeft click: turn on   Right click: menu" end
            local lines = { "Bluetooth on" }
            local conn = bt_connected()
            if #conn == 0 then lines[#lines + 1] = "No devices connected" end
            for _, d in ipairs(conn) do
                lines[#lines + 1] = "● " .. d.name .. (d.battery and string.format("  (%d%%)", d.battery) or "")
            end
            lines[#lines + 1] = ""
            lines[#lines + 1] = "Left click: turn off   Right click: devices"
            return table.concat(lines, "\n")
        end,
    }
    bt_render()
    return w
end

M.wifi_menu, M.bt_menu = wifi_show_menu, bt_show_menu

--------------------------------------------------------------------- polling
local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if started then return end
    started = true
    -- event-driven (NetworkManager / BlueZ D-Bus signals, dbuswatch.lua);
    -- slow polls only for Wi-Fi signal strength and as a safety net
    local dw = require("dbuswatch")
    dw.on_nm(M.wifi_refresh)
    dw.on_bluez(M.bt_refresh)
    gears.timer { timeout = 30,  autostart = true, call_now = true, callback = M.wifi_refresh }
    gears.timer { timeout = 120, autostart = true, call_now = true, callback = M.bt_refresh }
end

return M
