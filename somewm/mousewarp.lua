-- mousewarp.lua: keep the pointer on what has focus.
--   * a window gets focus and the pointer isn't over it → pointer jumps to its
--     centre (Alt+Tab, launches, workspace switch, keyboard focus moves…).
--     Mouse-driven focus (hover / click) never warps: checked by its activate
--     context, not by pointer position, because the warp runs M.delay later and
--     a fast-moving pointer is already over the next window by then (that
--     yanked it back to the window it just crossed).
--     Switching workspaces never warps either (see from_workspace_switch).
--   * M.attach(popup): opening the popup centres the pointer on it (unless it's
--     already over the popup), closing it
--     puts the pointer back on the focused window (otherwise focus-follows-
--     mouse would hand focus to whatever window the pointer was left over).
-- Toggle at runtime: require("mousewarp").enabled = false
local gears = require("gears")

-- hold = true: no warps for now (Win+Tab while it steps through windows)
local M = { enabled = true, delay = 0.05, hold = false }

local function inside(g, p)
    return p.x >= g.x and p.x < g.x + g.width and p.y >= g.y and p.y < g.y + g.height
end

local function busy()
    -- never yank the pointer while the user is dragging something
    if mousegrabber.isrunning() then return true end
    for _, pressed in pairs(mouse.coords().buttons or {}) do
        if pressed then return true end
    end
    return false
end

local open_popups = setmetatable({}, { __mode = "k" })
local function popup_open()
    for p in pairs(open_popups) do
        if p.visible then return true end
    end
    return false
end

-- Centre the pointer on anything with x/y/width/height (client, popup, wibox).
-- silent = no enter/leave/motion events (popups: don't hover-select a row).
function M.center(obj, silent)
    if not (obj and obj.valid ~= false) then return end
    local g = obj.geometry and obj:geometry() or obj
    if not (g and g.width and g.width > 0) then return end
    mouse.coords({ x = math.floor(g.x + g.width / 2), y = math.floor(g.y + g.height / 2) }, silent)
end

-- Topmost visible client at point p (client.get(s, true) is top → bottom).
local function client_at(s, p)
    for _, o in ipairs(client.get(s, true)) do
        if o:isvisible() and not o.minimized and inside(o:geometry(), p) then return o end
    end
end

-- Centre if it's visible, else the centre of a visible quarter/eighth, so
-- focus-follows-mouse can't hand focus to a window overlapping c.
local function visible_point(c)
    local g = c:geometry()
    local fr = { {.5,.5}, {.25,.25}, {.75,.25}, {.25,.75}, {.75,.75},
                 {.5,.15}, {.5,.85}, {.15,.5}, {.85,.5}, {.1,.1}, {.9,.9}, {.9,.1}, {.1,.9} }
    for _, f in ipairs(fr) do
        local p = { x = math.floor(g.x + g.width * f[1]), y = math.floor(g.y + g.height * f[2]) }
        if client_at(c.screen, p) == c then return p end
    end
end

local function warp_to_client(c)
    if not (M.enabled and not M.hold and c and c.valid) or awesome.startup then return end
    if c.minimized or not c:isvisible() or busy() or popup_open() then return end
    if inside(c:geometry(), mouse.coords()) and client_at(c.screen, mouse.coords()) == c then return end
    local p = visible_point(c)
    if p then mouse.coords(p) end
end

function M.to_focused() warp_to_client(client.focus) end

-- Workspace switches leave the pointer alone: focus restored by a tag switch
-- arrives as request::activate "autofocus.check_focus_tag", or as
-- "autofocus.check_focus" right after a tag selection change (the same
-- context also fires when a window closes; that one still warps).
-- Jumping to a window on another workspace (run-or-raise, launch, taskbar)
-- uses its own context and still warps.
local now = require("lgi").GLib.get_monotonic_time   -- µs
local last_tag_switch = 0
local last_ctx = setmetatable({}, { __mode = "k" })  -- client -> activate context
local last_ctx_at = setmetatable({}, { __mode = "k" })  -- client -> when (µs)
tag.connect_signal("property::selected", function() last_tag_switch = now() end)
client.connect_signal("request::activate", function(c, context)
    last_ctx[c], last_ctx_at[c] = context, now()
end)

local MOUSE_CTX = { mouse_enter = true, mouse_click = true }
local function from_mouse(c)   -- only a fresh context counts (a stale one
    return MOUSE_CTX[last_ctx[c] or ""] == true          -- must not block later
        and now() - (last_ctx_at[c] or 0) < 1000000      -- keyboard focus warps)
end

local function from_workspace_switch(c)
    local ctx = last_ctx[c]
    if ctx == "autofocus.check_focus_tag" then return true end
    return ctx == "autofocus.check_focus" and now() - last_tag_switch < 500000
end

-- Run after placement/arrange settle (new windows are positioned after focus).
local pending
client.connect_signal("focus", function(c)
    if not M.enabled then return end
    if from_workspace_switch(c) or from_mouse(c) then
        if pending then pending:stop(); pending = nil end
        return
    end
    if pending then pending:stop() end
    pending = gears.timer.start_new(M.delay, function()
        pending = nil
        if client.focus == c and not from_mouse(c) then warp_to_client(c) end
        return false
    end)
end)

function M.attach(popup)
    if open_popups[popup] ~= nil then return end
    open_popups[popup] = true
    popup:connect_signal("property::visible", function()
        if not M.enabled then return end
        if popup.visible then
            -- geometry is final only after the first layout pass
            gears.timer.start_new(M.delay, function()
                -- only if the pointer isn't on the popup already
                if popup.visible and not busy()
                    and not inside(popup:geometry(), mouse.coords()) then
                    M.center(popup, true)
                end
                return false
            end)
        else
            gears.timer.delayed_call(function()
                if not popup_open() then warp_to_client(client.focus) end
            end)
        end
    end)
end

return M
