-- vpn.lua: VPN switcher + public IP for the top bar (replaces GNOME Quick
-- Settings VPN toggles + IP-Finder extension).
--
--   local vpn = require("vpn")
--   ... vpn.ip_widget()  left of the clock: lock (green=VPN on, red=off) + public IP + flag
--
-- Lists NetworkManager WireGuard (and other VPN) connections. Picking one
-- deactivates the other VPNs first (two VPNs routing the same subnets would clash).
-- Left click: menu   Right click: refresh public IP
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    label = P.dim,
    on    = P.green,   -- clear green (gruvbox aqua-green)
    red   = P.red,   -- gruvbox red
    busy  = P.yellow,
    off   = P.dim,
    value = P.fg,
    bg1   = P.bg1,
}
local VPN_TYPES = { wireguard = true, vpn = true }
local esc = gears.string.xml_escape

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local LOCK_ON  = gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. "lock.svg"), C.on)
local LOCK_OFF = gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. "lock-open.svg"), C.red)

local state = {
    conns   = {},      -- { {name=, uuid=, type=, active=bool, device=}, ... }
    busy    = nil,     -- name being switched, for the spinner colour
    ip      = nil, country = nil, city = nil, org = nil, ip_time = nil,
    ip_widgets = setmetatable({}, { __mode = "k" }),   -- weak: widgets of unplugged screens get collected
    active_key = nil,
}

-- nmcli -t escapes ':' inside fields as '\:'
local function split_terse(line)
    local out, cur, i = {}, {}, 1
    while i <= #line do
        local ch = line:sub(i, i)
        if ch == "\\" and i < #line then
            cur[#cur + 1] = line:sub(i + 1, i + 1); i = i + 2
        elseif ch == ":" then
            out[#out + 1] = table.concat(cur); cur = {}; i = i + 1
        else
            cur[#cur + 1] = ch; i = i + 1
        end
    end
    out[#out + 1] = table.concat(cur)
    return out
end

local function flag(cc)
    if not cc or #cc ~= 2 then return "" end
    cc = cc:upper()
    local function ri(ch) -- regional indicator symbol, UTF-8 encoded
        local cp = 0x1F1E6 + ch:byte() - 65
        return string.char(0xF0, 0x9F, 0x87, 0x80 + (cp - 0x1F1C0) % 64)
    end
    return ri(cc:sub(1, 1)) .. ri(cc:sub(2, 2))
end

local function active_names()
    local t = {}
    for _, c in ipairs(state.conns) do if c.active then t[#t + 1] = c.name end end
    return t
end

local function render()
    local names = active_names()
    local fl = state.country and string.format('<span font="Noto Color Emoji 10">%s</span>', flag(state.country)) or ""

    -- IP widget: lock + public IP + flag (IP-Finder style)
    local on = #names > 0
    local ip_text = state.ip
        and string.format('<span foreground="%s">%s</span>', C.value, esc(state.ip))
        or string.format('<span foreground="%s">no IP</span>', C.label)
    for w in pairs(state.ip_widgets) do
        w.lock_widget.image = on and LOCK_ON or LOCK_OFF
        w.text_widget:set_markup(ip_text)
        w.flag_widget:set_markup(fl)
    end
end

-- The one public-IP lookup (ipinfo.io); weather.lua takes its location from
-- here too. on_ip(fn) listeners get the state table after each lookup.
local ip_listeners = {}
function M.on_ip(fn) table.insert(ip_listeners, fn) end
function M.ipinfo() return state end

function M.refresh_ip()
    awful.spawn.easy_async({ "curl", "-s", "--max-time", "6", "https://ipinfo.io/json" }, function(out)
        local ip = out:match('"ip"%s*:%s*"([^"]+)"')
        state.ip      = ip
        state.country = ip and out:match('"country"%s*:%s*"([^"]+)"') or nil
        state.city    = ip and out:match('"city"%s*:%s*"([^"]+)"') or nil
        state.org     = ip and out:match('"org"%s*:%s*"([^"]+)"') or nil
        state.loc     = ip and out:match('"loc"%s*:%s*"([^"]+)"') or nil
        state.ip_time = os.time()
        render()
        for i = #ip_listeners, 1, -1 do   -- a listener returning true unsubscribes
            local ok, done = pcall(ip_listeners[i], state)
            if ok and done == true then table.remove(ip_listeners, i) end
        end
    end)
end

function M.refresh(done)
    awful.spawn.easy_async({ "nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE,ACTIVE", "connection", "show" }, function(out)
        local conns = {}
        for line in out:gmatch("[^\n]+") do
            local f = split_terse(line)
            if VPN_TYPES[f[3]] then
                conns[#conns + 1] = { name = f[1], uuid = f[2], type = f[3], device = f[4], active = f[5] == "yes" }
            end
        end
        table.sort(conns, function(a, b) return a.name < b.name end)
        state.conns = conns
        local key = table.concat(active_names(), ",")
        if key ~= state.active_key then
            -- VPN changed (by us or externally): re-check public IP once routes settle
            if state.active_key ~= nil then gears.timer.start_new(2, function() M.refresh_ip(); return false end) end
            state.active_key = key
        end
        render()
        if done then done() end
    end)
end

local function notify(title, text, urgency)
    naughty.notification { title = title, text = text, timeout = 3, urgency = urgency or "normal", app_name = "VPN" }
end

-- Run nmcli argv lists one after another; stop at the first failure.
local function chain(cmds, on_done)
    local i = 0
    local function step(ok, err)
        if not ok then return on_done(false, err) end
        i = i + 1
        if i > #cmds then return on_done(true) end
        awful.spawn.easy_async(cmds[i], function(_, stderr, _, code)
            step(code == 0, stderr)
        end)
    end
    step(true)
end

function M.switch(target)   -- target: conn table, or nil = disconnect all
    local cmds = {}
    for _, c in ipairs(state.conns) do
        if c.active and (not target or c.uuid ~= target.uuid) then
            cmds[#cmds + 1] = { "nmcli", "connection", "down", "uuid", c.uuid }
        end
    end
    if target and not target.active then
        cmds[#cmds + 1] = { "nmcli", "connection", "up", "uuid", target.uuid }
    end
    if #cmds == 0 then return end
    state.busy = target and target.name or "off"
    render()
    chain(cmds, function(ok, err)
        state.busy = nil
        if ok then
            notify("VPN", target and ("Connected: " .. target.name) or "Disconnected")
        else
            notify("VPN switch failed", (err or ""):gsub("%s+$", ""), "critical")
        end
        M.refresh()
    end)
end

local menu
local function show_menu()
    if menu then menu:hide() end
    local items = {}
    for _, c in ipairs(state.conns) do
        items[#items + 1] = {
            (c.active and "●  " or "○  ") .. c.name,
            function() if c.active then M.switch(nil) else M.switch(c) end end,
        }
    end
    if #items == 0 then items[#items + 1] = { "(no VPN connections)", function() end } end
    items[#items + 1] = { "Disconnect all", function() M.switch(nil) end }
    items[#items + 1] = { "Refresh public IP", M.refresh_ip }
    items[#items + 1] = { "Edit connections…", function()   -- nm-connection-editor isn't installed
        awful.spawn({ os.getenv("TERMINAL") or "tilix", "-e", "nmtui-edit" })
    end }
    menu = awful.menu { items = items, theme = { width = dpi(220) } }
    menu:show()
end

local started = false
local function start()
    if started then return end
    started = true
    -- event-driven via NetworkManager D-Bus signals (dbuswatch.lua); the
    -- public IP is re-checked whenever connectivity changes
    local dw = require("dbuswatch")
    dw.on_nm(function() M.refresh() end)
    dw.on_connectivity(M.refresh_ip)
    gears.timer { timeout = 60,  autostart = true, call_now = true, callback = function() M.refresh() end }
    gears.timer { timeout = 600, autostart = true, call_now = true, callback = M.refresh_ip }
end

function M._tooltip(w)
    awful.tooltip {
        objects = { w },
        timer_function = function()
            -- only the active VPN, not the full list of connections
            local active = {}
            for _, c in ipairs(state.conns) do
                if c.active then active[#active + 1] = c.name end
            end
            local lines = {}
            lines[#lines + 1] = "VPN        " .. (#active > 0 and table.concat(active, ", ") or "off")
            lines[#lines + 1] = "Public IP  " .. (state.ip or "unknown")
            if state.city or state.country then
                lines[#lines + 1] = "Location   " .. (state.city or "?") .. ", " .. (state.country or "?")
            end
            if state.org then lines[#lines + 1] = "Network    " .. state.org end
            if state.ip_time then lines[#lines + 1] = "Checked    " .. os.date("%H:%M:%S", state.ip_time) end
            lines[#lines + 1] = ""
            lines[#lines + 1] = "Left click: switch VPN   Right click: refresh IP"
            return table.concat(lines, "\n")
        end,
    }
end

function M.ip_widget()
    local lock = wibox.widget { widget = wibox.widget.imagebox, resize = true,
                                forced_width = dpi(14), forced_height = dpi(14) }
    local text = wibox.widget { widget = wibox.widget.textbox, markup = "…" }
    local fl   = wibox.widget { widget = wibox.widget.textbox, markup = "" }
    local w = wibox.widget {
        {
            { { lock, valign = "center", widget = wibox.container.place },
              text, fl, spacing = dpi(6), layout = wibox.layout.fixed.horizontal },
            left = dpi(10), right = dpi(10),
            widget = wibox.container.margin,
        },
        bg     = C.bg1,
        shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    w.lock_widget, w.text_widget, w.flag_widget = lock, text, fl
    state.ip_widgets[w] = true
    w:buttons {
        awful.button({}, 1, function() show_menu() end),
        awful.button({}, 3, M.refresh_ip),
    }
    M._tooltip(w)
    start()
    render()
    return w
end

M.show_menu = show_menu
return M
