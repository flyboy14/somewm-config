-- GNOME-style OSD for volume / brightness / mic mute.
--   local osd = require("osd")
--   osd.volume("wpctl set-volume @DEFAULT_AUDIO_SINK@ 6%+")  -- run, then show
--   osd.show("brightness", 40)
--   osd.mic(HOME .. "/scripts/thinkpad_mic_mute.sh")
-- One popup is reused; each call refreshes it and restarts the hide timer.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    fg     = P.fg,
    dim    = P.dim,
    accent = P.accent,
    red    = P.red,
    bg     = P.bg,
    trough = P.bg1,
}
require("ui").bind(C, "accent")
local TIMEOUT = 1.5

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end
local ICONS = {
    volume      = icon("osd-volume", C.fg),
    volume_mute = require("ui").layered_icon(icon_dir, { { "volume-mute-speaker", C.dim }, { "volume-mute-x", C.red } }),
    brightness  = icon("osd-brightness", C.fg),
    mic         = icon("osd-mic", C.fg),
    mic_off     = icon("osd-mic-off", C.red),
    kbd         = icon("osd-kbd", C.fg),
    kbd_off     = icon("osd-kbd", C.dim),
    dnd         = icon("dnd", C.fg),
    dnd_off     = icon("dnd", C.dim),
}

local img = wibox.widget { widget = wibox.widget.imagebox, resize = true,
    forced_width = dpi(26), forced_height = dpi(26) }
local bar = wibox.widget {
    widget           = wibox.widget.progressbar,
    max_value        = 100,
    value            = 0,
    forced_width     = dpi(220),
    forced_height    = dpi(6),
    shape            = gears.shape.rounded_bar,
    bar_shape        = gears.shape.rounded_bar,
    background_color = C.trough,
    color            = C.fg,
}
local bar_box = wibox.widget { bar, valign = "center", widget = wibox.container.place }
local label = wibox.widget { widget = wibox.widget.textbox, forced_width = dpi(44),
    halign = "right" }

local popup = awful.popup {
    widget = {
        {
            img, bar_box, label,
            spacing = dpi(14),
            layout  = wibox.layout.fixed.horizontal,
        },
        margins = { left = dpi(18), right = dpi(18), top = dpi(12), bottom = dpi(12) },
        widget  = wibox.container.margin,
    },
    bg           = C.bg,
    border_width = dpi(1),
    border_color = C.trough,
    shape        = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(14)) end,
    ontop        = true,
    visible      = false,
    placement    = function(d)
        -- somewm places popups compositor-side: margins are ignored, offset
        -- (negative y = up from the bottom edge) is honoured.
        awful.placement.bottom(d, { offset = { x = 0, y = -dpi(90) } })
    end,
}
popup._esc_ignore = true   -- passive: Esc must not be grabbed for it (escclose.lua)

local hide_timer = gears.timer { timeout = TIMEOUT, single_shot = true,
    callback = function() popup.visible = false end }

-- kind: "volume" | "brightness" | "kbd" | "mic"; pct: 0..100 (nil for mic);
-- muted: volume/mic muted state; text: label instead of "NN%" (e.g. "Low")
function M.show(kind, pct, muted, text)
    if kind == "mic" then
        img.image = muted and ICONS.mic_off or ICONS.mic
        bar_box.visible = false
        label.forced_width = nil
        label.markup = string.format('<span foreground="%s">Microphone %s</span>',
            muted and C.red or C.fg, muted and "muted" or "on")
    else
        bar_box.visible = true
        label.forced_width = dpi(44)
        pct = math.max(0, math.min(100, math.floor((pct or 0) + 0.5)))
        if kind == "volume" then
            img.image = (muted or pct == 0) and ICONS.volume_mute or ICONS.volume
            bar.color = muted and C.dim or C.fg
        elseif kind == "kbd" then
            img.image = pct == 0 and ICONS.kbd_off or ICONS.kbd
            bar.color = C.fg
        else
            img.image = ICONS.brightness
            bar.color = C.fg
        end
        bar.value = pct
        if text then
            label.markup = string.format('<span foreground="%s">%s</span>',
                pct == 0 and C.dim or C.fg, gears.string.xml_escape(text))
        else
            label.markup = string.format('<span foreground="%s">%d%%</span>',
                (kind == "volume" and muted) and C.dim or C.fg, pct)
        end
    end
    popup.screen = awful.screen.focused()
    popup.visible = true
    hide_timer:again()
end

-- Window layout switch: theme's layout icon + readable name, no bar.
local LAYOUT_NAMES = {
    tile = "Tile", tileleft = "Tile left", tilebottom = "Tile bottom", tiletop = "Tile top",
    max = "Maximized", fullscreen = "Fullscreen", fairv = "Fair", fairh = "Fair horizontal",
    dwindle = "Dwindle", spiral = "Spiral", floating = "Floating", magnifier = "Magnifier",
    cornernw = "Corner",
}
function M.layout(l)
    local name = (l or awful.layout.get(awful.screen.focused()) or {}).name or "?"
    img.image = beautiful["layout_" .. name]
    bar_box.visible = false
    label.forced_width = nil
    label.markup = string.format('<span foreground="%s">%s</span>', C.fg,
        gears.string.xml_escape(LAYOUT_NAMES[name] or name))
    popup.screen = awful.screen.focused()
    popup.visible = true
    hide_timer:again()
end

-- Do Not Disturb toggle (a notification couldn't announce it: DND holds them).
function M.dnd(on)
    img.image = on and ICONS.dnd or ICONS.dnd_off
    bar_box.visible = false
    label.forced_width = nil
    label.markup = string.format('<span foreground="%s">Do Not Disturb %s</span>', C.fg,
        on and "on" or "off")
    popup.screen = awful.screen.focused()
    popup.visible = true
    hide_timer:again()
end

-- Keyboard layout (us/ru) switch. Programmatic switches (per-app restore on
-- focus, fileopen's temporary us) call M.kbd_quiet() first so they stay silent.
local GLib = require("lgi").GLib
local kbd_quiet_until = 0
function M.kbd_quiet(sec)
    kbd_quiet_until = GLib.get_monotonic_time() + (sec or 0.4) * 1e6
end
function M.kbd_layout(text)
    if awesome.startup or GLib.get_monotonic_time() < kbd_quiet_until then return end
    img.image = ICONS.kbd
    bar_box.visible = false
    label.forced_width = nil
    label.markup = string.format('<span foreground="%s">%s</span>', C.fg,
        gears.string.xml_escape(text))
    popup.screen = awful.screen.focused()
    popup.visible = true
    hide_timer:again()
end

-- Run a volume-changing command (or none), then show the sink state.
function M.volume(cmd)
    local q = "wpctl get-volume @DEFAULT_AUDIO_SINK@"
    awful.spawn.easy_async_with_shell((cmd and (cmd .. "; ") or "") .. q, function(out)
        local v = tonumber(out:match("Volume:%s*([%d%.]+)"))
        if v then M.show("volume", v * 100, out:find("MUTED") ~= nil) end
    end)
end

-- Run a mic-mute command, then show the source state.
function M.mic(cmd)
    local q = "pactl get-source-mute @DEFAULT_SOURCE@"
    awful.spawn.easy_async_with_shell((cmd and (cmd .. " >/dev/null 2>&1; ") or "") .. q, function(out)
        M.show("mic", nil, out:find("yes") ~= nil)
    end)
end

return M
