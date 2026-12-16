-- Native run-or-raise (replaces the run-or-raise GNOME extension and jumpapp,
-- which relies on X11 wmctrl and can't see Wayland windows).
--
-- If no window matches: spawn `cmd`.
-- If windows match: focus the one used last, switching to its workspace; when
-- one of them already has the focus, go to the next one (cycling).
-- With bring=true the window is pulled to the current workspace instead
-- (run-or-raise's "move-window-to-active-workspace").
local awful = require("awful")

local M = {}

local function matches(c, pats)
    local class    = (c.class or ""):lower()
    local instance = (c.instance or ""):lower()
    for _, p in ipairs(pats) do
        if class:find(p, 1, true) or instance:find(p, 1, true) then return true end
    end
    return false
end

-- pats: substring pattern(s) on class/instance, or a function(c) -> bool.
function M.run_or_raise(cmd, pats, bring)
    if type(pats) == "string" then pats = { pats } end
    local match = type(pats) == "function" and pats or function(c) return matches(c, pats) end
    local list = {}
    for _, c in ipairs(client.get()) do
        if c.valid and match(c) and not c.skip_taskbar then
            list[#list + 1] = c
        end
    end
    if #list == 0 then
        local ok, ws = pcall(require, "workspaces")
        if ok and ws.note_launch then ws.note_launch(type(pats) == "table" and pats or nil) end
        awful.spawn(cmd)
        return
    end
    -- Already in the app: cycle to the next window (fixed order, so every
    -- window is reachable). Coming from another app: the one used last.
    local target
    local index = {}
    for i, c in ipairs(list) do
        index[c] = i
        if c == client.focus then target = list[i % #list + 1] end
    end
    if not target then
        for _, c in ipairs(awful.client.focus.history.list) do   -- newest first
            if index[c] then target = c; break end
        end
    end
    target = target or list[1]

    if bring then
        local t = awful.screen.focused().selected_tag
        if t then target:move_to_tag(t) end
    elseif target.first_tag and not target.first_tag.selected then
        target.first_tag:view_only()
    end
    target.minimized = false
    target:activate { context = "run_or_raise", raise = true }
end

-- Letters are bound by keycode globally (kbfix.lua). KP_2 is also KP_Down
-- when NumLock is off, so bind its keycode directly.
local KEYCODES = { KP_2 = 88 }

--- Helper returning an awful.key for a run-or-raise entry.
function M.key(mods, key, cmd, pats, desc, bring)
    local code = KEYCODES[key]
    return awful.key {
        modifiers   = mods,
        key         = code and ("#" .. code) or key,
        on_press    = function() M.run_or_raise(cmd, pats, bring) end,
        description = desc,
        group       = "apps",
    }
end

return M
