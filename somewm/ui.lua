-- Shared UI bits for the bar modules: a named colour palette that follows the
-- active theme (theme menu: gruvbox / catppuccin / nord), plus small helpers.
--   local P = require("ui").C        -- P.fg, P.dim, P.accent, P.red, ...
--   local ui = require("ui")         -- ui.shq(s), ui.read_file(path), ui.rounded(r)
-- Modules keep their own semantic tables (C.busy, C.label, ...) mapped onto
-- these names, so a theme switch recolours everything consistently.
local beautiful = require("beautiful")
local gears     = require("gears")

local M = {}

-- status colours the themes don't define, per theme
local STATUS = {
    gruvbox    = { yellow = "#fabd2f", green = "#8ec07c", blue = "#83a598", lime = "#b8bb26",
                   red = "#fb4934", accent = "#fe8019", dim = "#928374" },
    catppuccin = { yellow = "#f9e2af", green = "#a6e3a1", blue = "#89b4fa", lime = "#a6e3a1",
                   red = "#f38ba8", accent = "#fab387", dim = "#7f849c" },
    nord       = { yellow = "#ebcb8b", green = "#a3be8c", blue = "#81a1c1", lime = "#a3be8c",
                   red = "#bf616a", accent = "#d08770", dim = "#7b88a1" },
}

local function theme_name()
    local p = beautiful.theme_path or ""
    for name in pairs(STATUS) do
        if p:find("/" .. name .. "/", 1, true) then return name end
    end
    return "gruvbox"
end
M.theme = theme_name()

local S = STATUS[M.theme]

-- Theme accent = colour of the active power profile (same colours as the
-- battery mode line / profile dropdown). The profile is cached by
-- powerprofile.lua in ~/.cache/somewm/power-profile (used at startup); a
-- profile change recolours live via M.set_accent (no config reload).
M.PROFILE_COLOR = { ["power-saver"] = S.green, balanced = "#4f8ff7", performance = S.accent }
M.PROFILE_CACHE = gears.filesystem.get_cache_dir() .. "power-profile"
local function cached_profile()
    local f = io.open(M.PROFILE_CACHE, "r")
    if not f then return nil end
    local p = f:read("*l"); f:close()
    return p
end
M.profile = cached_profile()
local ACCENT = M.PROFILE_COLOR[M.profile or ""] or S.accent
-- focused window border follows the accent too
beautiful.border_color_active = ACCENT

M.C = {
    fg     = beautiful.fg_normal or "#ebdbb2",
    bg     = beautiful.bg_normal or "#282828",
    bg1    = beautiful.bg_focus or "#3c3836",    -- raised surfaces, pills, selection
    dim    = S.dim,                             -- labels, idle/off states
    accent = ACCENT,                            -- highlights, busy, popup borders (= power profile colour)
    orange = S.accent,                          -- the theme's own accent, fixed
    border = ACCENT,                            -- selected tag / focused task underline
    red    = S.red,
    yellow = S.yellow,
    green  = S.green,
    blue   = S.blue,
    lime   = S.lime,
    brand  = "#d97757",                         -- Claude spark (brand colour, theme-independent)
}

-- Live accent changes. Modules that copy the accent into their own tables
-- register them with M.bind(tbl, key); anything built once (popup borders,
-- pre-tinted icons) registers a hook with M.on_accent(fn(color)).
local bound, hooks = {}, {}
function M.bind(tbl, key) bound[#bound + 1] = { tbl, key } end
function M.on_accent(fn) hooks[#hooks + 1] = fn end

function M.set_accent(color)
    if not color or color == M.C.accent then return end
    M.C.accent, M.C.border = color, color
    beautiful.border_color_active = color
    beautiful.notification_border_color = color
    for _, b in ipairs(bound) do b[1][b[2]] = color end
    for _, fn in ipairs(hooks) do
        local ok, err = pcall(fn, color)
        if not ok then gears.debug.print_warning("ui.set_accent hook: " .. tostring(err)) end
    end
    local c = client.focus
    -- Ask for a border refresh (per-window shade: instanceshade.lua). Never set
    -- c.border_color here: the public property marks the colour as set by hand,
    -- and the window then keeps it for good (ignores focus and later accents).
    if c and c.valid then c:emit_signal("request::border", "accent", {}) end
    for s in screen do   -- underline colours are read in the list callbacks
        for _, w in ipairs { s.mytaglist, s.mytasklist } do
            local now = w and (w._do_taglist_update_now or w._do_tasklist_update_now)
            if now then now() end
        end
    end
end

function M.shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

function M.read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- Render an SVG (vector, recoloured) at exactly size x size pixels, so the
-- imagebox blits it 1:1. Loading the 24px bitmap and letting a bigger box
-- scale it (e.g. 24 -> 26) resamples it and blurs the strokes.
function M.svg_icon(path, size, color)
    local lgi = require("lgi")
    local data = M.read_file(path)
    local ok, handle = pcall(lgi.Rsvg.Handle.new_from_data, data or "")
    if not (data and ok and handle) then
        return gears.color.recolor_image(gears.surface.load_uncached(path), color)
    end
    local surf = lgi.cairo.ImageSurface(lgi.cairo.Format.ARGB32, size, size)
    handle:render_document(lgi.cairo.Context(surf), lgi.Rsvg.Rectangle { x = 0, y = 0, width = size, height = size })
    return gears.color.recolor_image(surf, color)
end

-- Stack several recoloured SVGs (same size) into one surface, e.g. a dim
-- speaker with a red "x":  ui.layered_icon(dir, {{"a", fg}, {"b", red}}, size)
-- size: render the layers as vectors at that pixel size (ui.svg_icon)
function M.layered_icon(dir, layers, size)
    local cairo = require("lgi").cairo
    local out, cr
    for _, l in ipairs(layers) do
        local s = size and M.svg_icon(dir .. l[1] .. ".svg", size, l[2])
            or gears.color.recolor_image(gears.surface.load_uncached(dir .. l[1] .. ".svg"), l[2])
        if not out then
            local w, h = gears.surface.get_size(s)
            out = cairo.ImageSurface(cairo.Format.ARGB32, w, h)
            cr = cairo.Context(out)
        end
        cr:set_source_surface(s, 0, 0)
        cr:paint()
    end
    return out
end

-- Root menu position: under the pointer, nudged left/up only if the menu
-- itself would leave the workarea. menufit.lua applies it to every root menu.
function M.menu_coords(items, theme)
    theme = theme or {}
    local W = theme.width or beautiful.menu_width or 100
    local H = theme.height or beautiful.menu_height or 16
    local B = 2 * (theme.border_width or beautiful.menu_border_width or 1)
    local w, h = W + B, #items * H + B
    local m = mouse.coords()
    local wa = (mouse.screen or require("awful").screen.focused()).workarea
    return {
        x = math.max(wa.x, math.min(m.x, wa.x + wa.width - w)),
        y = math.max(wa.y, math.min(m.y, wa.y + wa.height - h)),
    }
end

-- Bar widgets: no background of their own (they follow the bar); a rounded
-- highlight appears on hover and a stronger one while a button is held.
--   ui.hover(widget, { inset = 3, pad = 3, key = "volume" })
-- inset: vertical gap above/below the highlight (full-height bar items use 3
-- to match the 20px pills); pad: horizontal padding added inside it.
-- key: the widget also stays lit while any popup/menu registered under that
-- key with ui.track(obj, key) is visible, however it was opened (click or a
-- hotkey such as Mod4+x / Mod4+a).
local tracked  = {}   -- key -> weak set of popups/menus
local hovering = {}   -- key -> weak set of repaint functions
local function is_active(key)
    for o in pairs(tracked[key] or {}) do
        if (o.wibox and o.wibox.visible) or (not o.wibox and o.visible) then return true end
    end
    return false
end
local function repaint(key)
    for fn in pairs(hovering[key] or {}) do fn() end
end
function M.track(obj, key)
    tracked[key] = tracked[key] or setmetatable({}, { __mode = "k" })
    if tracked[key][obj] then return obj end
    tracked[key][obj] = true
    -- awful.menu objects never emit property::visible; their wibox does
    local src = (obj.wibox and obj.wibox.connect_signal) and obj.wibox or obj
    src:connect_signal("property::visible", function() repaint(key) end)
    repaint(key)
    return obj
end
local function mix(a, b, t)
    local function rgb(h) h = h:gsub("#", "")
        return tonumber(h:sub(1, 2), 16), tonumber(h:sub(3, 4), 16), tonumber(h:sub(5, 6), 16) end
    local r1, g1, b1 = rgb(a)
    local r2, g2, b2 = rgb(b)
    return string.format("#%02x%02x%02x", r1 + (r2 - r1) * t, g1 + (g2 - g1) * t, b1 + (b2 - b1) * t)
end
-- Give an existing wibox.container.background the hover/held/active look
-- (used directly by taglist/tasklist templates from their create_callback).
function M.hover_attach(bg, opts)
    opts = opts or {}
    local dpi = beautiful.xresources.apply_dpi
    local inset = opts.inset or 0
    local top, bottom = opts.inset_top or inset, opts.inset_bottom or inset
    -- offset baked into the path: somewm ignores cr:translate() in shapes
    local r = dpi(4)
    local shape = function(cr, ww, h)
        local y0, y1 = top, h - bottom
        cr:new_sub_path()
        cr:arc(ww - r, y0 + r, r, -math.pi / 2, 0)
        cr:arc(ww - r, y1 - r, r, 0, math.pi / 2)
        cr:arc(r, y1 - r, r, math.pi / 2, math.pi)
        cr:arc(r, y0 + r, r, math.pi, 3 * math.pi / 2)
        cr:close_path()
    end
    local inside, held = false, false
    -- The shape is set only while a highlight shows: somewm re-evaluates every
    -- widget shape on each bar relayout, and ~20 idle shapes cost real CPU.
    local function paint()
        local color = held and mix(M.C.bg1, M.C.fg, 0.12)
            or (inside or (opts.key and is_active(opts.key))) and M.C.bg1 or nil
        if color == bg.bg then return end
        bg.shape = color and shape or nil
        bg.bg = color
    end
    if opts.key then
        hovering[opts.key] = hovering[opts.key] or setmetatable({}, { __mode = "k" })
        hovering[opts.key][paint] = true
        bg._hover_paint = paint   -- keep the weakly held painter alive with the widget
    end
    bg:connect_signal("mouse::enter", function() inside = true; paint() end)
    bg:connect_signal("mouse::leave", function() inside, held = false, false; paint() end)
    bg:connect_signal("button::press", function() held = true; paint() end)
    bg:connect_signal("button::release", function() held = false; paint() end)
    return bg
end

function M.hover(w, opts)
    opts = opts or {}
    local wibox = require("wibox")
    local pad = opts.pad or 0
    local inner = pad > 0 and wibox.container.margin(w, pad, pad, 0, 0) or w
    return M.hover_attach(wibox.container.background(inner), opts)
end

-- Hit-test a horizontal bar by column: pointer events anywhere in the bar's
-- height (incl. the screen-edge row above the pills' 3px insets) go to the
-- widget at that x, as if the pointer were on the bar's vertical centre.
-- Covers hover (popups), clicks and scrolls: both drawable paths use find_widgets.
function M.column_hits(wb)
    local d = wb._drawable
    if not d or d._column_hits then return wb end
    local orig = d.find_widgets
    d.find_widgets = function(self, x, _)
        return orig(self, x, math.floor(wb.height / 2))
    end
    d._column_hits = true
    return wb
end

function M.rounded(r)
    return function(cr, w, h) gears.shape.rounded_rect(cr, w, h, r) end
end

return M
