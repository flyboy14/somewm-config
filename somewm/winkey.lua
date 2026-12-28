-- A lone tap of the Win key runs an action (GNOME's overlay key); Win stays a
-- plain modifier for every hotkey, click and scroll.
--   require("winkey").setup { action = function() ... end }
-- The action runs on RELEASE, and only if since the press: no hotkey fired, no
-- mouse button or wheel was used, no drag is going on, no other modifier was
-- added, and it was short (cfg.tap). While a popup with its own keygrabber is
-- open the grabber gets the key instead, so nothing happens here.
-- Not detectable: Win + a key that isn't bound to anything (it goes straight
-- to the app); released within cfg.tap it counts as a tap.
local awful = require("awful")
local gears = require("gears")
local GLib  = require("lgi").GLib

local M = {}

local cfg = { tap = 0.4, action = function() end }   -- longest tap, seconds
local WIN = { Super_L = true, Super_R = true }

local pressed_at, last_press   -- pressed_at: nil = not a tap (any more)
local function now() return GLib.get_monotonic_time() / 1e6 end
local function used() pressed_at = nil end

local function on_press()
    local t = now()
    -- a held key repeats its binding: that's the same press going on
    local delay = (tonumber((awful.input or {}).keyboard_repeat_delay) or 500) / 1000
    local again = last_press and t - last_press < delay + 0.2
    last_press = t
    if not again then pressed_at = t end
end

local function on_release()
    local t0 = pressed_at
    pressed_at, last_press = nil, nil
    if not t0 or now() - t0 > cfg.tap or mousegrabber.isrunning() then return end
    cfg.action()
end

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if started then return end
    started = true
    local keys = {}
    for name in pairs(WIN) do
        -- the modifier counts from after the press until after the release
        keys[#keys + 1] = awful.key { modifiers = {}, key = name, on_press = on_press }
        keys[#keys + 1] = awful.key { modifiers = { "Mod4" }, key = name, on_release = on_release }
    end
    awful.keyboard.append_global_keybindings(keys)
    -- any other hotkey, and any button / wheel on a window...
    key.connect_signal("press", function(k) if not WIN[k.key] and not WIN[k.keysym] then used() end end)
    client.connect_signal("button::press", used)
    -- ... on the desktop (nothing else is bound to Win + button there) ...
    local desktop = {}
    for b = 1, 7 do desktop[b] = awful.button({ "Mod4" }, b, used) end
    awful.mouse.append_global_mousebindings(desktop)
    -- ... or on the bars (wiboxes have no class-wide button signal)
    local function watch_bars()
        for s in screen do
            for _, bar in ipairs { s.mywibox or false, s.mytaskbar or false } do
                if bar and not bar._winkey then
                    bar._winkey = true
                    bar:connect_signal("button::press", used)
                end
            end
        end
    end
    gears.timer.delayed_call(watch_bars)
    screen.connect_signal("request::desktop_decoration", function() gears.timer.delayed_call(watch_bars) end)
end

return M
