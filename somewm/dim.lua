-- Inactive window dimming: unfocused windows are DARKENED (not made
-- transparent) by click-through black overlays. Per screen: the focused window
-- is untouched, and so is the last active window of every other screen.
--   require("dim").setup { darken = 0.30 }
--   require("dim").toggle()        -- Mod4+Shift+d in rc.lua
--
-- somewm has no per-window brightness, only opacity, so each dimmed window
-- gets plain rectangular wiboxes (input_passthrough) covering exactly its
-- VISIBLE part: its rectangle minus every window stacked above it, so an
-- overlay never darkens the window on top. Normal windows' overlays live in
-- the plain-wibox band (above normal windows, below ontop ones); an ontop
-- window's overlay is ontop too.
-- Never dimmed: fullscreen, cfg.exclude classes, minimized/hidden windows,
-- and nothing on the current screen while no window has focus (desktop click).
local awful = require("awful")
local gears = require("gears")
local wibox = require("wibox")
local cairo = require("lgi").cairo

local M = {}

local cfg = {
    darken  = 0.30,   -- black overlay alpha: 0 = off, 1 = black
    exclude = { "mpv", "vlc", "org.videolan.VLC",
                "flame" .. "shot",   -- split: somewm's X11 pre-scan flags the literal word
                "org.gnome.Loupe", "org.gnome.eog" },
}
local enabled = true
local paused = {}      -- name -> true: lifted for now (capture.lua)
local excluded = {}
local pool = {}        -- free overlay wiboxes
local used = {}        -- overlays shown in the current refresh

local function rebuild_excludes()
    excluded = {}
    for _, cls in ipairs(cfg.exclude) do excluded[cls] = true end
end

local function color()
    return string.format("#000000%02x", math.floor(cfg.darken * 255 + 0.5))
end

-- Overlays are window-sized surfaces: moving or resizing one means a repaint
-- and a texture upload. Hovering between windows needs the same few rectangles
-- again and again, so an overlay that already has the right place, layer and
-- colour is shown as it is; only new rectangles cost anything.
local SPARE = 8   -- hidden overlays kept for reuse (a few MB each)
local function key_of(r, ontop)
    return table.concat({ r.x, r.y, r.width, r.height, tostring(ontop), color() }, ",")
end

local function pull(list, key)
    for i = #list, 1, -1 do
        if list[i]._dim_key == key then return table.remove(list, i) end
    end
end

local function take(r, ontop, prev)
    local key = key_of(r, ontop)
    local w = pull(prev, key) or pull(pool, key)
    if not w then
        w = #pool >= SPARE and table.remove(pool, 1) or wibox {   -- 1 = unused longest
            visible           = false,
            input_passthrough = true,
            type              = "utility",
            bg                = color(),
            widget            = wibox.widget.base.empty_widget(),
        }
        w._dim_overlay, w._dim_key = true, key
        w.ontop = ontop
        w:geometry { x = r.x, y = r.y, width = r.width, height = r.height }
        w.bg = color()
    end
    if not w.visible then w.visible = true end
    used[#used + 1] = w
end

local function rect(g) return cairo.RectangleInt { x = g.x, y = g.y, width = g.width, height = g.height } end

local function dimmable(c, bright)
    return enabled and cfg.darken > 0 and c ~= bright and not c.fullscreen
        and not excluded[c.class or ""] and c.type ~= "desktop"
end

-- Draw layer, as in somewm's declare.c: tiled windows are always drawn below
-- floating ones, whatever was raised last. client.get(s, true) ignores that
-- (a clicked tiled window is listed above a floating one that covers it).
local function layer(c)
    local l = c.first_tag and c.first_tag.layout
    if not (c.floating or c.fullscreen or c.maximized or l == awful.layout.suit.floating) then return 0 end
    local o = c
    for _ = 1, 8 do   -- a dialog with no layer of its own takes its parent's
        if o.ontop then return 50 end
        if o.fullscreen then return 40 end
        if o.above then return 30 end
        if o.below then return 10 end
        if not o.transient_for then break end
        o = o.transient_for
    end
    return 20
end

-- Windows of a screen, really top -> bottom.
local function stack(s)
    local list, key = client.get(s, true), {}   -- top -> bottom within a layer
    for i, c in ipairs(list) do key[c] = layer(c) * 10000 - i end
    table.sort(list, function(a, b) return key[a] > key[b] end)
    return list
end
M.stack = stack   -- also used by mousewarp.lua

local function shown(c) return c.valid and c:isvisible() and not c.minimized and not c.hidden end

-- The window of a screen that stays bright: the focused one, else the visible
-- one that had the focus last there, else the top one. nil = dim nothing.
local function bright_on(s, order)
    local f = client.focus
    if f and f.screen == s then return f end
    if not f and awful.screen.focused() == s then return nil end
    for _, c in ipairs(awful.client.focus.history.list) do   -- newest first
        if c.valid and c.screen == s and shown(c) then return c end
    end
    for _, c in ipairs(order) do if shown(c) then return c end end
end

local function refresh_now()
    local prev = used
    used = {}
    if enabled and not next(paused) then
        for s in screen do
            local order = stack(s)
            local bright = bright_on(s, order)
            local covered = cairo.Region.create()
            for _, c in ipairs(bright and order or {}) do
                if shown(c) then
                    local g = c:geometry()
                    if dimmable(c, bright) then
                        local vis = cairo.Region.create_rectangle(rect(g))
                        vis:subtract(covered)
                        for i = 0, vis:num_rectangles() - 1 do
                            local r = vis:get_rectangle(i)
                            take(r, c.ontop, prev)
                        end
                    end
                    covered:union_rectangle(rect(g))
                end
            end
        end
    end
    -- hide overlays not reused this round (take() removed the reused ones)
    for _, w in ipairs(prev) do w.visible = false; pool[#pool + 1] = w end
    while #pool > SPARE do table.remove(pool, 1) end
end

-- coalesce bursts of signals into one refresh per main-loop turn
local queued = false
function M.refresh()
    if queued then return end
    queued = true
    gears.timer.delayed_call(function() queued = false; refresh_now() end)
end

function M.toggle()
    enabled = not enabled
    M.refresh()
    return enabled
end

function M.enabled() return enabled end
-- Lift the dimming for a while without touching the user's on/off choice.
function M.pause(name, on)
    paused[name] = on and true or nil
    M.refresh()
end
function M._overlays()   -- test hook: rectangles dimmed right now
    local out = {}
    for _, w in ipairs(used) do out[#out + 1] = w:geometry() end
    return out
end

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    rebuild_excludes()
    if started then M.refresh(); return end
    started = true

    -- the opacity-based version left windows translucent: reset once
    for _, c in ipairs(client.get()) do if c.opacity < 1 then c.opacity = 1 end end

    for _, sig in ipairs { "focus", "unfocus", "request::manage", "request::unmanage", "raised", "lowered",
                           "property::geometry", "property::minimized", "property::hidden",
                           "property::fullscreen", "property::floating", "property::maximized",
                           "property::above", "property::below", "property::ontop", "property::sticky",
                           "tagged", "untagged", "property::class", "property::screen" } do
        client.connect_signal(sig, M.refresh)
    end
    tag.connect_signal("property::selected", M.refresh)
    tag.connect_signal("property::layout", M.refresh)
    screen.connect_signal("property::geometry", M.refresh)
    M.refresh()
end

return M
