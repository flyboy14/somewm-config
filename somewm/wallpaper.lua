-- wallpaper.lua: wallpaper selector (desktop right-click menu → wallpaper).
--
-- Images come from ~/.local/share/backgrounds (yours, incl. the GNOME
-- picks) and /usr/share/backgrounds/gnome (dark variants). Anything
-- gdk-pixbuf can't read (jxl, svg) and every size mismatch is handled by
-- ImageMagick: a "cover"-cropped PNG per screen size is cached in
-- ~/.cache/somewm/wallpapers, thumbnails in ~/.cache/somewm/wallpapers/thumbs.
-- The choice is kept in ~/.config/somewm/wallpaper ("" = theme default).
--
--   local wp = require("wallpaper")
--   in request::wallpaper:  if wp.apply(s) then return end
--   menu item:              { "wallpaper", wp.menu_items() }

local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local HOME  = os.getenv("HOME")
local CONF  = gears.filesystem.get_configuration_dir() .. "wallpaper"
local CACHE = gears.filesystem.get_cache_dir() .. "wallpapers/"
local THUMB = CACHE .. "thumbs/"
local TW, TH = dpi(168), dpi(105)

local SOURCES = {
    { name = "Mine",  dir = HOME .. "/.local/share/backgrounds" },
    { name = "GNOME", dir = "/usr/share/backgrounds/gnome", filter = function(f)
        return not f:match("%-l%.%w+$")          -- dark variants only
    end },
}
local EXT = { jpg = true, jpeg = true, png = true, webp = true, jxl = true, svg = true }

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    accent = P.accent,
    label  = P.dim,
    bg1    = P.bg1,
}
require("ui").bind(C, "accent")

local shq = require("ui").shq

local function read_choice()
    local f = io.open(CONF, "r")
    if not f then return nil end
    local p = (f:read("*l") or ""):gsub("%s+$", "")
    f:close()
    return p ~= "" and p or nil
end

local function write_choice(p)
    local f = io.open(CONF, "w")
    if f then f:write((p or "") .. "\n"); f:close() end
end

local function list_dir(src)
    local out = {}
    local p = io.popen("find " .. shq(src.dir) .. " -maxdepth 1 -type f 2>/dev/null | sort")
    if not p then return out end
    for f in p:lines() do
        local ext = (f:match("%.(%w+)$") or ""):lower()
        if EXT[ext] and (not src.filter or src.filter(f)) then out[#out + 1] = f end
    end
    p:close()
    return out
end

-- stable cache key: path + mtime + size (memoised per session)
local keys = {}
local function key(path)
    if keys[path] then return keys[path] end
    local p = io.popen("stat -c '%Y %s' " .. shq(path) .. " 2>/dev/null")
    local st = p and p:read("*l") or ""
    if p then p:close() end
    local h = 5381
    for i = 1, #(path .. st) do h = (h * 33 + (path .. st):byte(i)) % 4294967296 end
    keys[path] = string.format("%08x", h)
    return keys[path]
end

local function exists(p) return gears.filesystem.file_readable(p) end

-- Serialised ImageMagick jobs so a burst of thumbnails doesn't fork 40 procs.
local queue, busy = {}, false
local function run_queue()
    if busy or #queue == 0 then return end
    busy = true
    local job = table.remove(queue, 1)
    awful.spawn.easy_async({ "sh", "-c", job.cmd }, function()
        busy = false
        if job.done then job.done() end
        run_queue()
    end)
end
local function enqueue(cmd, done, front)
    table.insert(queue, front and 1 or #queue + 1, { cmd = cmd, done = done })
    run_queue()
end

local function rendered_path(path, w, h)
    return string.format("%s%s-%dx%d.png", CACHE, key(path), w, h)
end

local function render(path, w, h, done)
    local out = rendered_path(path, w, h)
    if exists(out) then return done(out) end
    gears.filesystem.make_directories(CACHE)
    -- [0]: first frame/page only; ^ + extent = cover crop, centred
    enqueue(string.format("magick %s -resize %dx%d^ -gravity center -extent %dx%d %s.tmp.png && mv %s.tmp.png %s",
        shq(path .. "[0]"), w, h, w, h, shq(out), shq(out), shq(out)),
        function() if exists(out) then done(out) end end, true)
end

local function thumb_path(path) return THUMB .. key(path) .. ".png" end

local pending = {}
local thumb_done_listeners = {}
local function ensure_thumb(path)
    local out = thumb_path(path)
    if exists(out) then return out end
    if pending[out] then return nil end
    pending[out] = true
    gears.filesystem.make_directories(THUMB)
    enqueue(string.format("magick %s -thumbnail %dx%d^ -gravity center -extent %dx%d %s",
        shq(path .. "[0]"), TW, TH, TW, TH, shq(out)), function()
            pending[out] = nil
            for _, fn in ipairs(thumb_done_listeners) do fn() end
        end)
    return nil
end

---------------------------------------------------------------------------
-- Applying
---------------------------------------------------------------------------
local current = read_choice()

local function show(s, png)
    awful.wallpaper {
        screen = s,
        widget = { image = png, resize = false, widget = wibox.widget.imagebox },
    }
end

-- Call from request::wallpaper; returns true when an image wallpaper is set
-- (or being prepared), false to let the theme default draw.
function M.apply(s)
    if not current or not exists(current) then return false end
    local g = s.geometry
    local png = rendered_path(current, g.width, g.height)
    if exists(png) then
        show(s, png)
    else
        local want = current
        render(current, g.width, g.height, function(out)
            if current == want and s.valid then show(s, out) end
        end)
    end
    return true
end

function M.set(path)
    current = path
    write_choice(path)
    for s in screen do s:emit_signal("request::wallpaper") end
end

function M.random()
    local all = {}
    for _, src in ipairs(SOURCES) do
        for _, f in ipairs(list_dir(src)) do if f ~= current then all[#all + 1] = f end end
    end
    if #all > 0 then M.set(all[math.random(#all)]) end
end

---------------------------------------------------------------------------
-- Picker: thumbnail grid popup
---------------------------------------------------------------------------
local picker, tab, grabber = nil, 1, nil
-- live accent change (ui.set_accent): recolour the popup border
require("ui").on_accent(function(col) if picker then picker.border_color = col end end)
local rebuild

local function thumb_widget(path)
    local t = ensure_thumb(path)
    local inner
    if t then
        inner = wibox.widget { image = t, resize = false, widget = wibox.widget.imagebox }
    else
        inner = wibox.widget {
            {
                markup = string.format('<span foreground="%s" size="small">%s</span>', C.label,
                    gears.string.xml_escape((path:match("[^/]+$") or ""):sub(1, 22))),
                halign = "center", valign = "center",
                widget = wibox.widget.textbox,
            },
            forced_width = TW, forced_height = TH,
            widget = wibox.container.place,
        }
    end
    local sel = path == current
    local box = wibox.widget {
        { inner, margins = dpi(3), widget = wibox.container.margin },
        bg     = sel and C.accent or C.bg1,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    box:connect_signal("mouse::enter", function() if path ~= current then box.bg = C.label end end)
    box:connect_signal("mouse::leave", function() box.bg = path == current and C.accent or C.bg1 end)
    box:buttons { awful.button({}, 1, function() M.set(path); rebuild() end) }
    awful.tooltip { objects = { box }, text = path }
    return box
end

local function tab_button(i, label)
    local active = i == tab
    local w = wibox.widget {
        {
            { markup = active and string.format('<span foreground="%s">%s</span>', "#282828", label) or label,
              widget = wibox.widget.textbox },
            left = dpi(10), right = dpi(10), top = dpi(2), bottom = dpi(2),
            widget = wibox.container.margin,
        },
        bg     = active and C.accent or C.bg1,
        shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    w:buttons { awful.button({}, 1, function() tab = i; rebuild() end) }
    return w
end

local COLS = 5

local function content()
    local files = list_dir(SOURCES[tab])
    local rows = wibox.layout.fixed.vertical()
    rows.spacing = dpi(8)
    local row
    for i, f in ipairs(files) do
        if (i - 1) % COLS == 0 then
            row = wibox.layout.fixed.horizontal()
            row.spacing = dpi(8)
            rows:add(row)
        end
        row:add(thumb_widget(f))
    end
    if #files == 0 then
        rows:add(wibox.widget { markup = "No images in " .. SOURCES[tab].dir, widget = wibox.widget.textbox })
    end

    local tabs = { spacing = dpi(6), layout = wibox.layout.fixed.horizontal }
    for i, src in ipairs(SOURCES) do
        tabs[#tabs + 1] = tab_button(i, string.format("%s (%d)", src.name, #list_dir(src)))
    end
    local close = wibox.widget {
        { { markup = "✕", widget = wibox.widget.textbox }, left = dpi(8), right = dpi(8), widget = wibox.container.margin },
        bg = C.bg1, shape = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    close:buttons { awful.button({}, 1, function() M.hide_picker() end) }
    local default_btn = wibox.widget {
        { { markup = "Theme default", widget = wibox.widget.textbox }, left = dpi(8), right = dpi(8), widget = wibox.container.margin },
        bg = current and C.bg1 or C.accent, shape = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    default_btn:buttons { awful.button({}, 1, function() M.set(nil); rebuild() end) }
    local random_btn = wibox.widget {
        { { markup = "Random", widget = wibox.widget.textbox }, left = dpi(8), right = dpi(8), widget = wibox.container.margin },
        bg = C.bg1, shape = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    random_btn:buttons { awful.button({}, 1, function() M.random(); rebuild() end) }

    return wibox.widget {
        {
            {
                { markup = "<b>Wallpaper</b>", widget = wibox.widget.textbox },
                tabs,
                { random_btn, default_btn, close, spacing = dpi(6), layout = wibox.layout.fixed.horizontal },
                expand = "inside",
                layout = wibox.layout.align.horizontal,
            },
            rows,
            spacing = dpi(12),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(14),
        widget  = wibox.container.margin,
    }
end

local PICKER_W = COLS * (TW + dpi(6)) + (COLS - 1) * dpi(8) + 2 * dpi(14)

-- coalesce: many thumbnails finishing → one redraw
local rebuild_timer = gears.timer { timeout = 0.25, single_shot = true, callback = function()
    if picker and picker.visible then picker.widget = content() end
end }
rebuild = function() rebuild_timer:again() end
table.insert(thumb_done_listeners, function() rebuild() end)

function M.hide_picker()
    if picker then picker.visible = false end
    if grabber then grabber:stop(); grabber = nil end
end

function M.picker(s)
    s = s or awful.screen.focused()
    if not picker then
        picker = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            minimum_width = PICKER_W, maximum_width = PICKER_W,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = C.accent,
            shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        require("mousewarp").attach(picker)   -- centre pointer on open, back to the window on close
    end
    picker.screen = s
    picker.widget = content()
    local wa, bw = s.workarea, picker.border_width or 0
    picker.x = wa.x + math.floor((wa.width - PICKER_W - 2 * bw) / 2)
    picker.y = wa.y + dpi(60)
    picker.visible = true
    if grabber then grabber:stop() end
    grabber = awful.keygrabber {
        autostart = true,
        stop_key  = "Escape",
        stop_callback = function() if picker then picker.visible = false end; grabber = nil end,
        keypressed_callback = function(_, _, key)
            if key == "Tab" then tab = tab % #SOURCES + 1; rebuild() end
        end,
    }
    -- warm the thumbnail cache for the other tab too
    for _, src in ipairs(SOURCES) do
        for _, f in ipairs(list_dir(src)) do ensure_thumb(f) end
    end
end

-- Items for the desktop menu's "wallpaper" submenu.
function M.menu_items()
    return {
        { "Choose…",       function() M.picker() end },
        { "Random",        function() M.random() end },
        { "Theme default", function() M.set(nil) end },
    }
end

return M
