-- Esc closes every open widget: popups (clock panel, power mode, claude
-- panels, clipboard/wallpaper pickers, …), awful.menus and tooltips.
--
--   require("escclose").install()   -- early in rc.lua, before modules make popups
--
-- * A plain Escape key is bound globally ONLY while an interactive popup is
--   visible, so apps keep receiving Esc the rest of the time.
-- * Widgets with their own keygrabber (menus, pickers, quick-ask, run prompt)
--   eat Esc themselves; when such a grabber ends on Esc, everything else
--   is closed too. (Quick-ask's "first Esc stops streaming" keeps working:
--   its grabber stays alive, so nothing else closes.)
-- * Passive popups are ignored: notification banners (naughty), and popups
--   flagged with `p._esc_ignore = true` (osd, claude alert bubble).
local gears = require("gears")
local awful = require("awful")

local M = {}

local popups  = setmetatable({}, { __mode = "k" })   -- popup -> true
local menus   = setmetatable({}, { __mode = "k" })   -- root awful.menu -> true
local closers = setmetatable({}, { __mode = "k" })   -- obj -> custom close fn
local esc_key, armed

local function interactive(p)
    return popups[p] and not p._esc_ignore and p.visible
end

local function any_open()
    for p in pairs(popups) do
        if interactive(p) then return true end
    end
    return false
end

local function refresh()
    local want = any_open()
    if want and not armed then
        awful.keyboard.append_global_keybinding(esc_key)
        armed = true
    elseif not want and armed then
        awful.keyboard.remove_global_keybinding(esc_key)
        armed = false
    end
end

--- Close everything that is open.
function M.close_all()
    for p in pairs(popups) do
        if interactive(p) then
            local fn = closers[p]
            if fn then pcall(fn) else p.visible = false end
        end
    end
    for m in pairs(menus) do
        if m.wibox and m.wibox.visible then pcall(m.hide, m) end
    end
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    refresh()
end

--- Use fn instead of `visible = false` to close obj (e.g. to stop its grabber).
function M.register(obj, fn) closers[obj] = fn end

function M.install()
    if M._installed then return end
    M._installed = true

    esc_key = awful.key({}, "Escape", function() M.close_all() end,
        { description = "close open widgets", group = "awesome" })

    -- track popups (naughty banners are skipped)
    local pmt = getmetatable(awful.popup)
    local create = pmt.__call
    pmt.__call = function(self, args, ...)
        local p = create(self, args, ...)
        local info = debug.getinfo(2, "S")
        if not (info and info.short_src:find("naughty", 1, true)) then
            popups[p] = true
            p:connect_signal("property::visible", function()
                gears.timer.delayed_call(refresh)
            end)
        end
        return p
    end

    -- track top-level menus (submenus close with their parent)
    local menu = awful.menu
    local new = menu.new
    menu.new = function(args, parent, ...)
        local m = new(args, parent, ...)
        if not parent then menus[m] = true end
        return m
    end

    -- a keygrabber that ends on Esc closes everything else as well
    local kg = _G.keygrabber
    local run = kg.run
    kg.run = function(f, ...)
        local function w(mod, key, event)
            local r = f(mod, key, event)
            if key == "Escape" and event == "press" then
                gears.timer.start_new(0.05, function()
                    if not kg.isrunning() then M.close_all() end
                    return false
                end)
            end
            return r
        end
        M._grab = w   -- test hook
        return run(w, ...)
    end
end

return M
