-- Power profile backend + GNOME-style dropdown (power-profiles-daemon API,
-- served here by tuned-ppd). No bar widget of its own: battery.lua draws the
-- active profile's glyph inside the battery icon and opens M.dropdown(w).
--   pp.get() / pp.set(p) / pp.step(+-1) / pp.label(p) / pp.on_change(fn)
--   pp.auto_check{ pct =, ac =, discharging = }  -- fed by battery.lua
-- Auto power saver (switch at the bottom of the dropdown, on by default): at
-- AUTO_PCT on battery it selects Power Saver once and puts the previous mode
-- back when plugged in. A mode picked by hand wins until the next charge.
-- Event-driven via dbuswatch.on_ppd (PropertiesChanged on the system bus).
local gears     = require("gears")
local wibox     = require("wibox")
local awful     = require("awful")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}
local P = require("ui").C

local BUS  = "org.freedesktop.UPower.PowerProfiles"
local PATH = "/org/freedesktop/UPower/PowerProfiles"
local ORDER = { "power-saver", "balanced", "performance" }
local LABEL = { ["power-saver"] = "Power Saver", balanced = "Balanced", performance = "Performance" }
local ui = require("ui")
local COLOR = ui.PROFILE_COLOR   -- shared with battery.lua; also drives the theme accent (ui.lua)
-- (was: same as the battery mode line

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local icons = {}
local function icon(p)
    if not icons[p] then
        icons[p] = gears.color.recolor_image(
            gears.surface.load_uncached(icon_dir .. "ppd-" .. p .. ".svg"), COLOR[p] or P.fg)
    end
    return icons[p]
end

local state = { profile = nil }
local listeners = {}
local popup, render_popup

-- cache the profile (ui.lua reads it at startup) and recolour live
local function sync_accent(p)
    if not p then return end
    local f = io.open(ui.PROFILE_CACHE, "w")
    if f then f:write(p, "\n"); f:close() end
    ui.set_accent(COLOR[p])
end

local function changed(p)
    if p == state.profile then return end
    state.profile = p
    sync_accent(p)
    for _, fn in ipairs(listeners) do pcall(fn, p) end
    if popup and popup.visible then render_popup() end
end

local function refresh()
    awful.spawn.easy_async({ "busctl", "--system", "get-property", BUS, PATH, BUS, "ActiveProfile" },
        function(out) changed(out:match('^s "([%w-]+)"')) end)
end

local function apply(p)
    changed(p)   -- optimistic; the D-Bus signal confirms
    awful.spawn.easy_async({ "busctl", "--system", "set-property", BUS, PATH, BUS, "ActiveProfile", "s", p },
        function(_, _, _, code) if code ~= 0 then refresh() end end)
end

-- ------------------------------------------------------- auto power saver
local AUTO_PCT  = 20
local AUTO_FILE = gears.filesystem.get_cache_dir() .. "power-auto"
-- engaged: already acted in this discharge; prev: mode to put back (nil = none).
-- Kept on disk so a config reload or reboot neither re-triggers nor forgets it.
local auto = { on = true, engaged = false, prev = nil }
do
    local f = io.open(AUTO_FILE, "r")
    if f then
        local on, engaged, prev = (f:read("*l") or ""):match("^(%w+) (%w+) ([%w-]+)")
        f:close()
        if on then
            auto.on, auto.engaged = on == "on", engaged == "engaged"
            auto.prev = LABEL[prev] and prev or nil
        end
    end
end
local function auto_save()
    local f = io.open(AUTO_FILE, "w")
    if not f then return end
    f:write(auto.on and "on" or "off", " ", auto.engaged and "engaged" or "idle", " ", auto.prev or "none", "\n")
    f:close()
end

local last_bat
function M.auto_check(bat)
    last_bat = bat or last_bat
    local b, cur = last_bat, state.profile
    if not (auto.on and b and cur) then return end   -- profile unknown yet: on_change retries
    if not auto.engaged then
        if b.ac or not b.discharging or b.pct > AUTO_PCT then return end
        auto.engaged = true
        auto.prev = cur ~= "power-saver" and cur or nil
        auto_save()
        if auto.prev then
            apply("power-saver")
            require("naughty").notification { title = "Power Saver on", timeout = 10,
                text = string.format("Battery at %d%%. %s comes back when you plug in.", b.pct, LABEL[auto.prev]) }
        end
    elseif b.ac or b.pct > AUTO_PCT + 5 then   -- plugged in, or charged while off
        local prev = auto.prev
        auto.engaged, auto.prev = false, nil
        auto_save()
        if prev and cur == "power-saver" then apply(prev) end
    end
end

function M.auto_enabled() return auto.on end
function M.auto_toggle()
    auto.on, auto.engaged, auto.prev = not auto.on, false, nil
    auto_save()
    M.auto_check()
    if popup and popup.visible then render_popup() end
end

-- Mode picked by the user: nothing to put back later.
function M.set(p)
    if auto.prev then auto.prev = nil; auto_save() end
    apply(p)
end

listeners[#listeners + 1] = function() M.auto_check() end

local function index(p)
    for i, v in ipairs(ORDER) do if v == p then return i end end
    return 2
end
function M.step(d)  M.set(ORDER[math.max(1, math.min(#ORDER, index(state.profile) + d))]) end
function M.cycle()  M.set(ORDER[index(state.profile) % #ORDER + 1]) end
function M.get()    return state.profile end
function M.label(p) return LABEL[p] or p end
function M.on_change(fn) listeners[#listeners + 1] = fn end

-- ---------------------------------------------------------------- dropdown
local ROW_W = dpi(190)

local function row(p)
    local active = p == state.profile
    local bg = wibox.widget {
        {
            {
                { image = icon(p), resize = true, forced_width = dpi(16), forced_height = dpi(16),
                  widget = wibox.widget.imagebox },
                valign = "center", widget = wibox.container.place,
            },
            { markup = string.format('<span foreground="%s">%s</span>', active and P.fg or P.dim, LABEL[p]),
              widget = wibox.widget.textbox },
            nil,
            spacing = dpi(10),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(10), right = dpi(10), top = dpi(7), bottom = dpi(7),
        widget = wibox.container.margin,
    }
    local check = wibox.widget {
        markup = active and string.format('<span foreground="%s">✓</span>', P.accent) or "",
        halign = "right", widget = wibox.widget.textbox,
    }
    local box = wibox.widget {
        { bg, { check, right = dpi(10), widget = wibox.container.margin }, layout = wibox.layout.align.horizontal },
        bg     = active and P.bg1 or nil,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        forced_width = ROW_W,
        widget = wibox.container.background,
    }
    box:connect_signal("mouse::enter", function() box.bg = P.bg1 end)
    box:connect_signal("mouse::leave", function() box.bg = active and P.bg1 or nil end)
    box:buttons(gears.table.join(awful.button({}, 1, function()
        M.set(p)
        popup.visible = false
    end)))
    return box
end

local function auto_row()
    local on = auto.on
    local knob = wibox.widget {
        { forced_width = dpi(10), forced_height = dpi(10), bg = on and P.bg or P.fg,
          shape = gears.shape.circle, widget = wibox.container.background },
        left = on and dpi(14) or dpi(2), right = on and dpi(2) or dpi(14),
        top = dpi(2), bottom = dpi(2), widget = wibox.container.margin,
    }
    local switch = wibox.widget {
        knob, bg = on and P.accent or P.dim, forced_width = dpi(26), forced_height = dpi(14),
        shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(7)) end,
        widget = wibox.container.background,
    }
    local box = wibox.widget {
        {
            { markup = string.format('<span foreground="%s">Auto saver at %d%%</span>', on and P.fg or P.dim, AUTO_PCT),
              widget = wibox.widget.textbox },
            nil,
            { switch, valign = "center", widget = wibox.container.place },
            layout = wibox.layout.align.horizontal,
        },
        left = dpi(10), right = dpi(10), top = dpi(7), bottom = dpi(7),
        widget = wibox.container.margin,
    }
    local bg = wibox.widget { box, forced_width = ROW_W, widget = wibox.container.background,
        shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end }
    bg:connect_signal("mouse::enter", function() bg.bg = P.bg1 end)
    bg:connect_signal("mouse::leave", function() bg.bg = nil end)
    bg:buttons(gears.table.join(awful.button({}, 1, function() M.auto_toggle() end)))
    return bg
end

render_popup = function()
    local rows = { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    rows[#rows + 1] = { markup = string.format('<span foreground="%s">Power Mode</span>', P.dim),
                        widget = wibox.widget.textbox }
    for _, p in ipairs(ORDER) do rows[#rows + 1] = row(p) end
    rows[#rows + 1] = { color = P.bg1, forced_height = dpi(1), forced_width = ROW_W,
                        orientation = "horizontal", widget = wibox.widget.separator }
    rows[#rows + 1] = auto_row()
    popup.widget = wibox.widget { rows, margins = dpi(8), widget = wibox.container.margin }
end

M._popup = function() return popup end
function M.is_open() return popup ~= nil and popup.visible == true end
-- barwidgets' tooltip wrapper keeps every tooltip hidden while this is true
_G.somewm_dropdown_open = M.is_open

-- Open (or close) the list under the pointer; tooltips stay hidden while open.
function M.dropdown()
    if not popup then
        popup = awful.popup {
            widget       = wibox.widget.textbox(),
            ontop        = true,
            visible      = false,
            bg           = beautiful.bg_normal,
            border_width = dpi(2),
            border_color = P.accent,
            shape        = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        popup:connect_signal("mouse::leave", function() popup.visible = false end)
        ui.on_accent(function(col) if popup then popup.border_color = col end end)
    end
    if popup.visible then popup.visible = false; return end
    render_popup()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = ROW_W + 2 * dpi(8) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min(mc.x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    popup.visible = true
end

require("dbuswatch").on_ppd(refresh)
gears.timer { timeout = 300, autostart = true, callback = refresh }   -- fallback
refresh()

return M
