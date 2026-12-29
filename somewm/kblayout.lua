-- Per-app keyboard layout (like GNOME's "switch input sources per window",
-- keyed by app instead of window).
--
-- Whenever the layout group changes, it is saved for the focused app
-- (class / app_id). When focus moves to a window, its app's saved group is
-- restored; apps never seen before get M.default (0 = us). Saved choices
-- persist in ~/.cache/somewm/kb-layout-per-app across restarts.
local gears = require("gears")

local M = {
    default = 0,
    -- Always start in this group on focus, never remembered: these apps have
    -- single-letter hotkeys that don't work in ru (VLC "f" = fullscreen).
    pinned = { ["vlc"] = 0, ["org.videolan.vlc"] = 0, ["mpv"] = 0 },
}

local file = gears.filesystem.get_cache_dir() .. "kb-layout-per-app"
local per_app = {}

local function app_key(c)
    local k = (c and (c.class or c.instance)) or ""
    k = k:lower()
    return k ~= "" and k or nil
end

local function load()
    local f = io.open(file, "r")
    if not f then return end
    for line in f:lines() do
        local k, g = line:match("^(.-)\t(%d+)$")
        if k then per_app[k] = tonumber(g) end
    end
    f:close()
end

local save_timer
local function save()
    -- debounce: layout toggles can come in bursts
    if save_timer then save_timer:again() return end
    save_timer = gears.timer.start_new(2, function()
        save_timer = nil
        local f = io.open(file, "w")
        if not f then return false end
        for k, g in pairs(per_app) do f:write(k, "\t", g, "\n") end
        f:close()
        return false
    end)
end

-- Shift then Alt: xkb turns that Alt press into the layout switch, so apps see
-- Alt go down and up with nothing in between = "focus the menu bar" (Slack and
-- other Electron apps, Firefox). A Ctrl tap while Alt is still down makes it
-- not a lone Alt. Only Shift is an active modifier in that order; Alt then
-- Shift has Mod1 and needs nothing, a switch from Lua normally has neither.
local function break_lone_alt()
    local mods = awesome._active_modifiers or {}
    if #mods == 0 or not client.focus or keygrabber.isrunning() then return end
    local shift = false
    for _, m in ipairs(mods) do
        if m == "Shift" then shift = true
        elseif m ~= "Lock" and m ~= "Mod2" then return end   -- Caps / Num Lock
    end
    if not shift then return end
    root.fake_input("key_press", 37)     -- Control_L
    root.fake_input("key_release", 37)
end

function M.setup(args)
    for k, v in pairs(args or {}) do M[k] = v end
    load()

    -- Remember: any layout change belongs to the focused app. A restore below
    -- also lands here, but then it just re-saves the same value.
    awesome.connect_signal("xkb::group_changed", function()
        break_lone_alt()
        local k = app_key(client.focus)
        if not k or M.pinned[k] then return end
        local g = awesome.xkb_get_layout_group()
        if per_app[k] ~= g then
            per_app[k] = g
            save()
        end
    end)

    -- Restore on focus.
    client.connect_signal("focus", function(c)
        local k = app_key(c)
        if not k then return end
        local g = M.pinned[k] or per_app[k] or M.default
        if g ~= awesome.xkb_get_layout_group() then
            require("osd").kbd_quiet()   -- automatic restore: no OSD
            awesome.xkb_set_layout_group(g)
        end
    end)
end

M._per_app = per_app   -- for inspection
return M
