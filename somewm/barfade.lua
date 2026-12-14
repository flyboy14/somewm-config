-- Dynamic bar transparency: the top and bottom wibars are semi-transparent
-- unless a visible window touches them (within `reach` px, so tiled windows
-- sitting one gap away count); then they fade back to solid.
-- Widget backgrounds inside the bars (pills, tabs, hover highlights) fade
-- along: each one's set_bg is wrapped, so whatever colour a module sets is
-- drawn with the bar's current opacity on top of its own alpha.
--   require("barfade").attach(s, { s.mywibox, s.mytaskbar })
local gears     = require("gears")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local cfg = {
    alpha    = 0.4,       -- opacity of the background when nothing touches the bar
    reach    = dpi(8),    -- a window this close counts as touching (useless_gap is 4)
    duration = 0.12,      -- fade time, seconds
    steps    = 6,
}

local bars = setmetatable({}, { __mode = "k" })   -- wibar -> { s, level, target, timer }

local function bg_at(level)
    local r, g, b = gears.color.parse_color(beautiful.bg_normal or "#282828")
    return string.format("#%02x%02x%02x%02x",
        math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5),
        math.floor(level * 255 + 0.5))
end

-- a widget background's requested colour as r,g,b,a (nil = none / not a plain colour)
local function rgba_of(bg)
    if bg == nil then return nil end
    if type(bg) == "string" then
        local r, g, b, a = gears.color.parse_color(bg)
        if r then return { r, g, b, a } end
        return nil
    end
    if type(bg) == "userdata" and bg.get_rgba then              -- cairo solid pattern
        local ok, status, r, g, b, a = pcall(bg.get_rgba, bg)   -- lgi: status, r, g, b, a
        if ok and status == "SUCCESS" then return { r, g, b, a } end
    end
    return nil
end

local function scaled(c, level)
    return string.format("#%02x%02x%02x%02x", math.floor(c[1] * 255 + 0.5),
        math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5),
        math.floor(c[4] * level * 255 + 0.5))
end

-- take over a background container: remember what modules ask for, draw it scaled
local function adopt(w, st)
    local f = rawget(w, "_barfade")
    if f then f.st = st; return f end
    local orig = rawget(w, "set_bg") or w.set_bg
    f = { st = st, orig = orig, req = rgba_of(w._private.background), raw = nil }
    rawset(w, "_barfade", f)
    rawset(w, "set_bg", function(self, bg)
        local c = rgba_of(bg)
        f.req, f.raw = c, (c == nil) and bg or nil
        if c then orig(self, scaled(c, f.st.level)) else orig(self, bg) end
    end)
    return f
end

local function fade_children(bar, st)
    local root = bar.widget
    if not root or not root.get_all_children then return end
    for _, w in ipairs(root:get_all_children()) do
        if w._private and rawget(w, "set_bg") then              -- background containers
            local f = adopt(w, st)
            if f.req then f.orig(w, scaled(f.req, st.level)) end
        end
    end
end

local function set_level(bar, st, level)
    st.level = level
    bar.bg = bg_at(level)
    fade_children(bar, st)
end

local function fade_to(bar, st, target)
    if st.target == target then return end
    st.target = target
    if st.timer then st.timer:stop() end
    local from, i = st.level, 0
    st.timer = gears.timer { timeout = cfg.duration / cfg.steps, autostart = true, callback = function()
        i = i + 1
        if not bar.valid then st.timer:stop(); return end
        set_level(bar, st, from + (target - from) * i / cfg.steps)
        if i >= cfg.steps then st.timer:stop(); st.timer = nil end
    end }
end

-- does geometry g reach within cfg.reach of the bar's inner edge?
local function touches(bar, g)
    local b = bar:geometry()
    if g.x + g.width <= b.x or g.x >= b.x + b.width then return false end   -- no horizontal overlap
    if bar.position == "bottom" then
        return g.y + g.height >= b.y - cfg.reach
    end
    return g.y <= b.y + b.height + cfg.reach
end

local function update()
    for bar, st in pairs(bars) do
        if bar.valid and st.s.valid then
            local solid = false
            for _, c in ipairs(st.s.clients) do   -- visible clients on this screen
                if not c.minimized and not c.hidden and c.type ~= "desktop" and c.type ~= "dock"
                    and touches(bar, c:geometry()) then
                    solid = true
                    break
                end
            end
            fade_to(bar, st, solid and 1 or cfg.alpha)
            if not st.timer then fade_children(bar, st) end     -- pick up rebuilt widgets (tabs)
        end
    end
end

-- coalesce bursts (dragging, layout rearrangement) into one check per loop
local pending = false
local function schedule()
    if pending then return end
    pending = true
    gears.timer.delayed_call(function() pending = false; update() end)
end

local connected = false
local function connect()
    if connected then return end
    connected = true
    for _, sig in ipairs { "property::geometry", "request::manage", "request::unmanage",
                           "property::minimized", "property::hidden", "property::fullscreen",
                           "property::maximized", "tagged", "untagged", "property::screen" } do
        client.connect_signal(sig, schedule)
    end
    tag.connect_signal("property::selected", schedule)
    tag.connect_signal("property::layout", schedule)
    screen.connect_signal("property::geometry", schedule)
end

function M.attach(s, list)
    connect()
    for _, bar in ipairs(list) do
        local st = { s = s, level = cfg.alpha, target = cfg.alpha }
        bars[bar] = st
        set_level(bar, st, cfg.alpha)
        bar:connect_signal("property::geometry", schedule)
    end
    schedule()
end

function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    schedule()
end

return M
