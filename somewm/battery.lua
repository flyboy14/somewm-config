-- Battery indicator for the top bar: bolt inside on AC, percentage inside on
-- battery, thin coloured line behind it = power mode (green/blue/orange) (click = power mode dropdown, scroll = screen brightness), tooltip with
-- time left / power draw / health, low-battery notifications. Auto power saver
-- at 20% lives in powerprofile.lua (switch in the dropdown).
--   local battery = require("battery")
--   battery.widget()
-- Reads /sys/class/power_supply in-process every 30 s (no spawns).
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local awful     = require("awful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    fg     = P.fg,
    dim    = P.dim,
    warn   = P.yellow,
    crit   = P.red,
    charge = P.green,
}
local PS = "/sys/class/power_supply/"
local LOW, CRITICAL = 10, 5

local function read(path)
    local f = io.open(path)
    if not f then return nil end
    local v = f:read("*l"); f:close()
    return v
end
local function num(path) return tonumber(read(path) or "") end

local function find_battery()
    for _, name in ipairs { "BAT0", "BAT1" } do
        if read(PS .. name .. "/type") == "Battery" then return PS .. name .. "/" end
    end
end
local BAT = find_battery()

local state = { pct = 0, status = "Unknown", ac = false, widgets = setmetatable({}, { __mode = "k" }),
                warned = nil }

local icon_surface   -- defined below

local function refresh()
    if not BAT then return end
    state.pct        = num(BAT .. "capacity") or 0
    state.status     = read(BAT .. "status") or "Unknown"
    state.ac         = read(PS .. "AC/online") == "1"
    state.energy     = num(BAT .. "energy_now") or num(BAT .. "charge_now")
    state.full       = num(BAT .. "energy_full") or num(BAT .. "charge_full")
    state.design     = num(BAT .. "energy_full_design") or num(BAT .. "charge_full_design")
    state.power      = num(BAT .. "power_now") or num(BAT .. "current_now")
    state.threshold  = num(BAT .. "charge_control_end_threshold")

    local discharging = state.status == "Discharging"
    if not discharging then
        state.warned = nil
    elseif state.pct <= CRITICAL and state.warned ~= "critical" then
        state.warned = "critical"
        naughty.notification { title = "Battery critical", urgency = "critical",
            text = string.format("%d%% left: plug in now", state.pct) }
    elseif state.pct <= LOW and not state.warned then
        state.warned = "low"
        naughty.notification { title = "Battery low",
            text = string.format("%d%% left", state.pct), timeout = 10 }
    end

    require("powerprofile").auto_check { pct = state.pct, ac = state.ac, discharging = discharging }

    for w in pairs(state.widgets) do
        w.icon.image = icon_surface()
    end
end

local function icon_color()
    -- Charging: no special colour, the bolt inside says it all.
    if state.status == "Discharging" then
        if state.pct <= 20 then return C.crit end   -- red from 20% down (no yellow stage)
    end
    return C.fg
end

-- somewm 2.1 (Clay) never calls custom :draw/:fit, so the icon is an SVG
-- generated per (level, colour, bolt) and cached in ~/.cache/somewm/battery/.
local cache_dir = gears.filesystem.get_cache_dir() .. "battery/"
gears.filesystem.make_directories(cache_dir)
local surfaces = {}
-- Thin line behind the battery (left edge) = active power mode.
local P_ = require("ui").C
-- balanced: a real blue (the theme "blue" is teal in gruvbox)
local MODE_COLOR = require("ui").PROFILE_COLOR   -- shared with powerprofile.lua / theme accent
local function profile() return require("powerprofile").get() end

-- Icon: on AC a bolt inside, on battery the percentage inside. Over the fill
-- the bolt/number is cut out (bg colour), over the empty part it's drawn in
-- the icon colour, so it stays readable at any level.
icon_surface = function()
    local lvl = math.floor(math.min(state.pct, 100) / 5 + 0.5) * 5
    local col = icon_color()
    local prof = profile()
    local mode_col = MODE_COLOR[prof]
    local on_ac = state.ac or state.status == "Charging"
    local key = string.format("%d-%d-%s-%s-%s", lvl, on_ac and -1 or state.pct, col:sub(2),
        on_ac and "ac" or "bat", prof or "x")
    if surfaces[key] then return surfaces[key] end
    local path = cache_dir .. key .. ".svg"
    local f = io.open(path, "w")
    if not f then return nil end
    local fillw = 17 * lvl / 100
    local bg = beautiful.bg_normal or "#282828"
    local inner
    if on_ac then
        inner = '<path d="M10.8 1.6 6.6 6.6h3l-1.2 3.8 4.4-5.2h-3z" fill="%s" stroke="%s" stroke-width="0.6" stroke-linejoin="round"/>'
        inner = string.format(inner, col, col) .. "|" .. string.format(inner, bg, bg)
    else
        local t = '<text x="10" y="%s" text-anchor="middle" font-family="Noto Sans" font-weight="bold" font-size="%s" fill="%s">%d</text>'
        local fs = state.pct >= 100 and "8.6" or "10"
        local ty = state.pct >= 100 and "9.1" or "9.6"   -- baseline that centres the digits
        inner = string.format(t, ty, fs, col, state.pct) .. "|" .. string.format(t, ty, fs, bg, state.pct)
    end
    local over_empty, over_fill = inner:match("^(.-)|(.*)$")
    f:write(string.format([[<svg xmlns="http://www.w3.org/2000/svg" width="50.8" height="24" viewBox="-3.4 0 25.4 12">
%s
<rect x="0.7" y="0.7" width="18.6" height="10.6" rx="2" fill="none" stroke="%s" stroke-width="1.4"/>
<rect x="20" y="3.6" width="2" height="4.8" rx="0.6" fill="%s"/>
<rect x="1.5" y="1.5" width="%.2f" height="9" rx="1" fill="%s"/>
<clipPath id="f"><rect x="1.5" y="1.5" width="%.2f" height="9"/></clipPath>
%s<g clip-path="url(#f)">%s</g></svg>]],
        mode_col and string.format('<rect x="-3.4" y="1" width="2.15" height="10" rx="0.9" fill="%s"/>', mode_col) or "",
        col, col, fillw, col, fillw, over_empty, over_fill))
    f:close()
    surfaces[key] = gears.surface.load_uncached(path)
    return surfaces[key]
end

local function hm(hours)
    if not hours or hours <= 0 or hours > 48 then return nil end
    return string.format("%d:%02d", math.floor(hours), math.floor((hours % 1) * 60))
end

local function tooltip_text()
    local lines = { string.format("Battery  %d%%  (%s%s)", state.pct, state.status,
        state.ac and ", on AC" or "") }
    local p = state.power and state.power / 1e6
    if p and p > 0.1 and state.energy then
        local e, f = state.energy / 1e6, (state.full or 0) / 1e6
        if state.status == "Discharging" then
            local t = hm(e / p); if t then lines[#lines + 1] = "Time left  " .. t end
        elseif state.status == "Charging" and f > e then
            local t = hm((f - e) / p); if t then lines[#lines + 1] = "Until full " .. t end
        end
        lines[#lines + 1] = string.format("Power      %.1f W", p)
    end
    if state.full and state.design and state.design > 0 then
        lines[#lines + 1] = string.format("Health     %d%% of design", math.floor(state.full / state.design * 100 + 0.5))
    end
    if state.threshold and state.threshold < 100 then
        lines[#lines + 1] = string.format("Charge limit %d%%", state.threshold)
    end
    local pp = require("powerprofile")
    if pp.get() then lines[#lines + 1] = "Power mode " .. pp.label(pp.get()) end
    return table.concat(lines, "\n")
end

-- Scroll = brightness. A touchpad swipe sends ~30-40 wheel events, so one
-- step needs several in the same direction (same idea as volume.lua).
-- rc.lua sets M.on_brightness(delta_pct).
local SCROLL_EVENTS, SCROLL_STEP = 2, 2   -- 2 events per 2%: twice the old 4
local GLib = require("lgi").GLib
local acc, acc_dir, acc_at = 0, 0, 0
local function scroll(dir)
    local now = GLib.get_monotonic_time() / 1e6
    -- a new gesture steps on its first event (no wind-up before anything moves)
    if dir ~= acc_dir or now - acc_at > 1 then acc, acc_dir = SCROLL_EVENTS - 1, dir end
    acc_at, acc = now, acc + 1
    if acc < SCROLL_EVENTS then return end
    acc = 0
    if M.on_brightness then M.on_brightness(dir * SCROLL_STEP) end
end
M._scroll = scroll   -- for tests

local started = false
function M.widget()
    if not BAT then return wibox.widget { widget = wibox.widget.textbox, visible = false } end
    local icon  = wibox.widget { widget = wibox.widget.imagebox, resize = true,
        forced_width = dpi(28), forced_height = dpi(13) }
    local w = wibox.widget { icon, valign = "center", widget = wibox.container.place }
    local m = wibox.widget { w, left = dpi(3), right = dpi(3), widget = wibox.container.margin }
    m.icon = icon
    state.widgets[m] = true
    local pp = require("powerprofile")
    m:buttons(gears.table.join(
        awful.button({}, 1, function() pp.dropdown(m) end),
        awful.button({}, 4, function() scroll(1) end),
        awful.button({}, 5, function() scroll(-1) end)))
    awful.tooltip { objects = { m }, timer_function = tooltip_text }
    if not started then
        started = true
        pp.on_change(function()
            for w in pairs(state.widgets) do w.icon.image = icon_surface() end
        end)
        gears.timer { timeout = 30, autostart = true, call_now = true, callback = refresh }
        -- React to plug in/out right away: udev power_supply events. BAT0's
        -- status lags AC by a moment, so re-read a couple of times after.
        local function on_event()
            refresh()
            gears.timer.start_new(1.5, function() refresh() return false end)
            gears.timer.start_new(4, function() refresh() return false end)
        end
        local pid = awful.spawn.with_line_callback(
            { "udevadm", "monitor", "--udev", "--subsystem-match=power_supply" },
            { stdout = function(line) if line:match("^UDEV") then on_event() end end })
        if type(pid) == "number" then
            awesome.connect_signal("exit", function() awesome.kill(pid, 15) end)
        end
    else
        refresh()
    end
    return m
end

M.refresh = refresh
return M
