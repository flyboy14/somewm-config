-- Inactive window dimming: unfocused windows are DARKENED (not made
-- transparent) by click-through black overlays; the focused window is
-- untouched.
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
-- and nothing at all while no window has focus (desktop click).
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

local function take(ontop)
    local w = table.remove(pool)
    if not w then
        w = wibox {
            visible           = false,
            input_passthrough = true,
            type              = "utility",
            bg                = color(),
            widget            = wibox.widget.base.empty_widget(),
        }
        w._dim_overlay = true
    end
    w.ontop = ontop
    used[#used + 1] = w
    return w
end

local function rect(g) return cairo.RectangleInt { x = g.x, y = g.y, width = g.width, height = g.height } end

local function dimmable(c)
    return enabled and cfg.darken > 0 and c ~= client.focus and not c.fullscreen
        and not excluded[c.class or ""] and c.type ~= "desktop"
end

local function refresh_now()
    local prev = used
    used = {}
    if enabled and client.focus then
        for s in screen do
            -- client.get(s, true) is top -> bottom in somewm (checked)
            local covered = cairo.Region.create()
            for _, c in ipairs(client.get(s, true)) do
                if c.valid and c:isvisible() and not c.minimized and not c.hidden then
                    local g = c:geometry()
                    if dimmable(c) then
                        local vis = cairo.Region.create_rectangle(rect(g))
                        vis:subtract(covered)
                        for i = 0, vis:num_rectangles() - 1 do
                            local r = vis:get_rectangle(i)
                            local w = take(c.ontop)
                            w:geometry { x = r.x, y = r.y, width = r.width, height = r.height }
                            w.bg = color()
                            w.visible = true
                        end
                    end
                    covered:union_rectangle(rect(g))
                end
            end
        end
    end
    -- hide overlays not reused this round
    local keep = {}
    for _, w in ipairs(used) do keep[w] = true end
    for _, w in ipairs(prev) do
        if not keep[w] then w.visible = false; pool[#pool + 1] = w end
    end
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

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    rebuild_excludes()
    if started then M.refresh(); return end
    started = true

    -- the opacity-based version left windows translucent: reset once
    for _, c in ipairs(client.get()) do if c.opacity < 1 then c.opacity = 1 end end

    for _, sig in ipairs { "focus", "unfocus", "manage", "unmanage", "raised", "lowered",
                           "property::geometry", "property::minimized", "property::hidden",
                           "property::fullscreen", "property::ontop", "property::sticky",
                           "tagged", "untagged", "property::class" } do
        client.connect_signal(sig, M.refresh)
    end
    tag.connect_signal("property::selected", M.refresh)
    screen.connect_signal("property::geometry", M.refresh)
    M.refresh()
end

return M
