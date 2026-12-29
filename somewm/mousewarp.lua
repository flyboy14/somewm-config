-- mousewarp.lua: keep the pointer on what has focus.
--   * a window gets focus and the pointer isn't over it → pointer jumps to its
--     centre, or the nearest spot no other window covers (Alt+Tab, launches, workspace switch, keyboard focus moves…).
--     Mouse-driven focus (hover / click) never warps: checked by its activate
--     context, not by pointer position, because the warp runs M.delay later and
--     a fast-moving pointer is already over the next window by then (that
--     yanked it back to the window it just crossed).
--     Switching workspaces never warps either (see from_workspace_switch).
--   * M.attach(popup): opening the popup centres the pointer on it (unless it's
--     already over the popup), closing it
--     puts the pointer back on the focused window (otherwise focus-follows-
--     mouse would hand focus to whatever window the pointer was left over).
--   * M.hold(popup), for popups you type into (launcher, clipboard, quick-asks):
--     opening or closing it never moves the pointer, and hovering windows
--     doesn't focus them while it is open (M.holding(), used by rc.lua). After
--     it closes the window that had the focus keeps it until the mouse moves.
-- Toggle at runtime: require("mousewarp").enabled = false
local gears = require("gears")
local cairo = require("lgi").cairo

-- last = where the pointer was last put (appswitch.lua: that's not a hover)
local M = { enabled = true, delay = 0.05, last = nil }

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

local function shown(o) return o.valid and o:isvisible() and not o.minimized and not o.hidden end

-- Topmost visible client at point p, in real draw order: floating / ontop
-- windows are above tiled ones whatever was raised last (client.get(s, true)
-- ignores that, so the pointer used to land on a window covering the target).
local function client_at(s, p)
    for _, o in ipairs(require("dim").stack(s)) do
        if shown(o) and inside(o:geometry(), p) then return o end
    end
end

local function rect(g) return cairo.RectangleInt { x = g.x, y = g.y, width = g.width, height = g.height } end

-- Where to put the pointer on c: its centre, or if another window covers that,
-- the nearest uncovered spot, MARGIN px clear of the edges where there is room
-- (focus-follows-mouse would hand focus to the covering window). Nil when c is
-- completely covered.
local MARGIN, ROOMY = 40, 80
local function visible_point(c)
    local g = c:geometry()
    local free = cairo.Region.create_rectangle(rect(g))
    free:intersect_rectangle(rect(c.screen.geometry))
    for _, o in ipairs(require("dim").stack(c.screen)) do
        if o == c then break end
        if shown(o) then free:subtract_rectangle(rect(o:geometry())) end
    end
    local cx, cy = math.floor(g.x + g.width / 2), math.floor(g.y + g.height / 2)
    if free:contains_point(cx, cy) then return { x = cx, y = cy } end
    local function clamp(v, from, size)
        local m = math.min(MARGIN, math.floor(size / 2))
        return math.max(from + m, math.min(v, from + size - 1 - m))
    end
    local best, best_d
    for i = 0, free:num_rectangles() - 1 do
        local r = free:get_rectangle(i)
        local p = { x = clamp(cx, r.x, r.width), y = clamp(cy, r.y, r.height) }
        p.x = math.max(r.x, math.min(p.x, r.x + r.width - 1))
        p.y = math.max(r.y, math.min(p.y, r.y + r.height - 1))
        local d = (p.x - cx) ^ 2 + (p.y - cy) ^ 2
        if r.width < ROOMY or r.height < ROOMY then d = d + 1e9 end   -- slivers last
        if not best or d < best_d then best, best_d = p, d end
    end
    return best
end

local function warp_to_client(c)
    if not (M.enabled and c and c.valid) or awesome.startup then return end
    if c.minimized or not c:isvisible() or busy() or popup_open() then return end
    if inside(c:geometry(), mouse.coords()) and client_at(c.screen, mouse.coords()) == c then return end
    local p = visible_point(c)
    if p then M.last = p; mouse.coords(p) end
end

function M.to_focused() warp_to_client(client.focus) end

-- For a window the user just asked for (capture.lua's editor): put the pointer
-- on it even if hovering took the focus away while it was opening. Waits until
-- its geometry has settled and no button is held; gives up after ~2 s.
function M.to_new(c)
    local tries, last = 0, nil
    gears.timer.start_new(M.delay, function()
        tries = tries + 1
        if not c.valid or tries > 40 then return false end
        local g = c:geometry()
        local key = table.concat({ g.x, g.y, g.width, g.height }, ",")
        local settled = key == last
        last = key
        if not settled or busy() or not c:isvisible() then return true end
        warp_to_client(c)
        if M.enabled and client.focus ~= c then c:activate { context = "new_window", raise = true } end
        return false
    end)
end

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

local held = setmetatable({}, { __mode = "k" })
local rest_at     -- pointer position at the last open / key / close of a held popup
local settling    -- closed, mouse not moved yet

-- Has the mouse stayed put since then? (A list row that merely appears under a
-- resting pointer must not take the selection.)
function M.rest() rest_at = mouse.coords() end
function M.resting()
    local m = mouse.coords()
    return rest_at ~= nil and m.x == rest_at.x and m.y == rest_at.y
end

local function held_open()
    for p in pairs(held) do if p.visible then return true end end
    return false
end
-- true = don't let hover change the focus now
function M.holding() return held_open() or (settling and M.resting()) or false end

-- First real mouse movement after closing: focus follows the mouse again, also
-- for the window the pointer is already in (it gets no new enter event).
client.connect_signal("mouse::move", function(c)
    if not settling or held_open() or M.resting() then return end
    settling = nil
    if c.valid and c ~= client.focus then c:activate { context = "mouse_enter", raise = false } end
end)

function M.hold(popup)
    if held[popup] then return end
    held[popup], open_popups[popup] = true, true
    popup:connect_signal("property::visible", function()
        M.rest()
        settling = not popup.visible or nil
    end)
end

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
