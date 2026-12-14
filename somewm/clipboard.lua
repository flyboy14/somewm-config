-- Clipboard manager: cliphist storage + native somewm picker.
--
-- Port of the GNOME clipboard-indicator@tudmotu.com setup:
--   history 450, preview 55 chars, strip-text, move-item-first,
--   Alt+F3 menu, Alt+1 / Alt+3 previous / next entry.
--
-- Storage: two `wl-paste --watch` processes pipe every new clipboard
-- selection (text and images) into cliphist (~/.cache/cliphist/db).
-- Text is trimmed before it is stored, so re-copying an entry dedupes
-- onto it and moves it to the top.
--
-- Picker keys: type to filter (case-insensitive, any layout),
-- Up/Down/PgUp/PgDn/Tab/Ctrl+n/p move, Enter copy, Delete remove entry,
-- Ctrl+u clear filter, Esc close. Mouse: click copies, wheel moves.
local awful     = require("awful")
local wibox     = require("wibox")
local gears     = require("gears")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local GLib      = require("lgi").GLib
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local cfg = {
    max_items = 450,
    preview   = 55,     -- chars shown per row (rows also ellipsize to width)
    rows      = 14,     -- visible rows
    wheel_step = 1,     -- rows per mouse-wheel notch (moves the view, not the selection)
    width     = dpi(560),
    cycle_timeout = 4,  -- s of Alt+1/Alt+3 idleness before the snapshot resets
}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    label  = P.dim,
    value  = P.fg,
    accent = P.accent,
    sel    = P.bg1,
    match  = P.yellow,
}
require("ui").bind(C, "accent")

local THUMBS = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/somewm-clip-thumbs"

-- ------------------------------------------------------------------
-- Storage (cliphist)
-- ------------------------------------------------------------------
local function store_cmd()
    return string.format("cliphist -max-items %d -max-dedupe-search %d -min-store-length 1 store",
        cfg.max_items, cfg.max_items)
end

function M.start_watchers()
    -- Anchored pgrep: the sh -c wrapper's own cmdline starts with "sh",
    -- so it never matches itself. Survives awesome.restart() without dupes.
    local strip = [=[sed -z 's/^[[:space:]]*//; s/[[:space:]]*$//']=]
    local text = string.format([=[wl-paste --type text --watch sh -c "%s | %s"]=],
        strip:gsub('"', '\\"'), store_cmd())
    local image = "wl-paste --type image --watch " .. store_cmd()
    -- Survives awesome.restart() without dupes: a watcher whose command line
    -- matches exactly is kept; one started with other settings (max_items
    -- changed) is replaced. Compared as plain strings, no regex quoting.
    local want = {
        text  = "wl-paste --type text --watch sh -c " .. strip .. " | " .. store_cmd(),
        image = image,
    }
    awful.spawn.easy_async({ "pgrep", "-af", "^wl-paste --type (text|image) --watch" }, function(out)
        local ok = {}
        for line in out:gmatch("[^\n]+") do
            local pid, cmdline = line:match("^(%d+) (.*)$")
            local kind = cmdline and cmdline:match("^wl%-paste %-%-type (%a+) %-%-watch")
            if kind and want[kind] then
                if cmdline == want[kind] and not ok[kind] then ok[kind] = true
                else awful.spawn({ "kill", pid }) end
            end
        end
        for kind, cmd in pairs({ text = text, image = image }) do
            if not ok[kind] then awful.spawn.with_shell("exec " .. cmd) end
        end
    end)
end

local function parse_list(stdout)
    local items = {}
    for line in stdout:gmatch("[^\n]+") do
        local id, preview = line:match("^(%d+)\t(.*)$")
        if id then
            local mime, w, h = preview:match("^%[%[ binary data .- (%w+) (%d+)x(%d+) %]%]$")
            local item = { id = id, preview = preview }
            if mime then
                item.image, item.mime, item.dims = true, mime, w .. "×" .. h
            end
            item.key = GLib.utf8_casefold(preview, -1)
            items[#items + 1] = item
        end
    end
    return items
end

local function fetch(cb)
    awful.spawn.easy_async({ "cliphist", "-preview-width", "300", "list" }, function(out)
        cb(parse_list(out or ""))
    end)
end

local function copy(item, cb)
    local mime = item.image and ("image/" .. (item.mime == "jpg" and "jpeg" or item.mime)) or nil
    local cmd = mime
        and { "sh", "-c", 'cliphist decode "$1" | wl-copy --type "$2"', "sh", item.id, mime }
        or  { "sh", "-c", 'cliphist decode "$1" | wl-copy', "sh", item.id }
    awful.spawn.easy_async(cmd, function() if cb then cb() end end)
end

local function delete(item, cb)
    awful.spawn.easy_async({ "sh", "-c", 'printf "%s\\t\\n" "$1" | cliphist delete', "sh", item.id },
        function() if cb then cb() end end)
end

-- Decode an image entry to a PNG file once, then hand back its path.
local thumb_pending = {}
local thumb_surf = {}   -- path -> small pre-scaled surface (false = unreadable)
local THUMB_W, THUMB_H = dpi(96), dpi(36)
-- Full-size screenshots (1920x1200…) were decoded on every render and scaled
-- on every frame; keep one small copy per entry instead.
local function load_thumb(path)
    if thumb_surf[path] ~= nil then return thumb_surf[path] end
    local src = gears.surface.load_uncached_silently(path, false)
    local small = false
    if src then
        local cairo = require("lgi").cairo
        local sw, sh = gears.surface.get_size(src)
        if sw > 0 and sh > 0 then
            local k = math.min(THUMB_W / sw, THUMB_H / sh, 1)
            local w, h = math.max(1, math.floor(sw * k)), math.max(1, math.floor(sh * k))
            small = cairo.ImageSurface.create(cairo.Format.ARGB32, w, h)
            local cr = cairo.Context(small)
            cr:scale(k, k)
            cr:set_source_surface(src, 0, 0)
            cr:get_source():set_filter(cairo.Filter.GOOD)
            cr:paint()
        end
        if src.finish then src:finish() end
    end
    thumb_surf[path] = small
    return small
end
local function with_thumb(item, cb)
    local path = THUMBS .. "/" .. item.id .. "." .. item.mime
    if gears.filesystem.file_readable(path) then return cb(path) end
    if thumb_pending[path] then return end
    thumb_pending[path] = true
    awful.spawn.easy_async({ "sh", "-c", 'mkdir -p "$1" && cliphist decode "$2" > "$3"',
        "sh", THUMBS, item.id, path }, function()
        thumb_pending[path] = nil
        if gears.filesystem.file_readable(path) then cb(path) end
    end)
end

-- ------------------------------------------------------------------
-- Picker popup
-- ------------------------------------------------------------------
local state = { items = {}, shown = {}, query = "", sel = 1, top = 1 }
local popup, grabber
-- live accent change (ui.set_accent): recolour the popup border
require("ui").on_accent(function(col) if popup then popup.border_color = col end end)

local function esc(s) return gears.string.xml_escape(s) end

-- LuaJIT (Lua 5.1): no utf8 library, use GLib's UTF-8 helpers.
local function ulen(s)
    if not GLib.utf8_validate(s, -1) then return nil end
    return GLib.utf8_strlen(s, -1)
end

local function utf8_trunc(s, n)
    local len = ulen(s)
    if not len or len <= n then return s end
    return GLib.utf8_substring(s, 0, n) .. "…"
end

local function utf8_drop_last(s)
    local len = ulen(s)
    if not len or len == 0 then return "" end
    return GLib.utf8_substring(s, 0, len - 1)
end

local function apply_filter()
    local q = GLib.utf8_casefold(state.query, -1)
    local shown = {}
    for _, it in ipairs(state.items) do
        if q == "" or it.key:find(q, 1, true) then shown[#shown + 1] = it end
    end
    state.shown = shown
    row_cache = {}
    state.sel, state.top = math.min(math.max(state.sel, 1), math.max(#shown, 1)), 1
end

local render  -- forward

-- Key repeat: Wayland leaves repeat to clients and somewm doesn't synthesize
-- it for keygrabbers, so held keys are repeated here using the configured
-- awful.input.keyboard_repeat_delay / keyboard_repeat_rate.
local REPEATABLE = { Up = true, Down = true, Prior = true, Next = true,
    Tab = true, ISO_Left_Tab = true, BackSpace = true, n = true, p = true }
local rep = { key = nil, delay = nil, tick = nil }

local function stop_repeat()
    if rep.delay then rep.delay:stop() end
    if rep.tick then rep.tick:stop() end
    rep.key, rep.delay, rep.tick = nil, nil, nil
end

local function start_repeat(mods, key, fn)
    stop_repeat()
    local input = awful.input or {}
    local delay = (tonumber(input.keyboard_repeat_delay) or 500) / 1000
    local rate  = tonumber(input.keyboard_repeat_rate) or 25
    if rate <= 0 then return end
    rep.key = key
    rep.delay = gears.timer.start_new(delay, function()
        if rep.key ~= key then return false end
        rep.tick = gears.timer {
            timeout = 1 / rate, autostart = true, call_now = true,
            callback = function()
                if rep.key ~= key or not (popup and popup.visible) then return stop_repeat() end
                fn(mods, key)
            end,
        }
        return false
    end)
end

local function close()
    stop_repeat()
    if grabber then grabber:stop() end
    if popup then popup.visible = false end
end

local function choose(item)
    if not item then return end
    close()
    copy(item)
end

local row_index = setmetatable({}, { __mode = "k" })   -- row widget -> item index (current render)
local row_cache = {}     -- item -> row widget, valid until the shown list changes
local counter_tb         -- "sel / n" textbox of the current render

local function counter_markup()
    local n = #state.shown
    return string.format('<span color="%s">%d / %d</span>', C.label, n == 0 and 0 or state.sel, n)
end

-- Move the highlight without rebuilding anything.
local function select_index(i)
    if i == state.sel then return end
    local old = state.shown[state.sel] and row_cache[state.shown[state.sel]]
    if old then old.bg = nil end
    state.sel = i
    local new = state.shown[i] and row_cache[state.shown[i]]
    if new then new.bg = C.sel end
    if counter_tb then counter_tb.markup = counter_markup() end
end

local function make_row(item, index, selected)
    local cached = row_cache[item]
    if cached then
        cached.bg = selected and C.sel or nil
        return cached
    end
    local content
    if item.image then
        local img = wibox.widget {
            forced_height = dpi(36),
            forced_width  = dpi(96),
            resize        = true,
            halign        = "left",
            widget        = wibox.widget.imagebox,
        }
        with_thumb(item, function(path) img.image = load_thumb(path) or nil end)
        content = wibox.widget {
            img,
            {
                markup = string.format('<span color="%s">%s %s</span>', C.label, item.mime, item.dims),
                widget = wibox.widget.textbox,
            },
            spacing = dpi(10),
            layout  = wibox.layout.fixed.horizontal,
        }
    else
        content = wibox.widget {
            markup    = string.format('<span color="%s">%s</span>', C.value,
                            esc(utf8_trunc(item.preview, cfg.preview))),
            ellipsize = "end",
            wrap      = "char",
            forced_height = dpi(20),
            widget    = wibox.widget.textbox,
        }
    end
    local row = wibox.widget {
        {
            {
                {
                    markup = string.format('<span color="%s">%d</span>', C.label, index),
                    align  = "right",
                    forced_width = dpi(26),
                    widget = wibox.widget.textbox,
                },
                content,
                spacing = dpi(10),
                layout  = wibox.layout.fixed.horizontal,
            },
            left = dpi(8), right = dpi(8), top = dpi(3), bottom = dpi(3),
            widget = wibox.container.margin,
        },
        bg     = selected and C.sel or nil,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    row_index[row] = index
    row_cache[item] = row
    -- Hover moves the selection (enter only fires on pointer motion, so the
    -- rebuild below can't loop; keyboard scrolling isn't hijacked by a still mouse).
    row:connect_signal("mouse::enter", function() select_index(index) end)
    row:buttons(gears.table.join(
        awful.button({}, 1, function() choose(item) end),
        awful.button({}, 3, function() delete(item, function()
            for i, it in ipairs(state.items) do if it == item then table.remove(state.items, i) break end end
            apply_filter(); render()
        end) end)
    ))
    return row
end

local function move(delta)
    local n = #state.shown
    if n == 0 then return end
    local sel = math.min(math.max(state.sel + delta, 1), n)
    -- keyboard: scroll just enough to keep the selection visible
    local top = state.top
    if sel < top then top = sel end
    if sel >= top + cfg.rows then top = sel - cfg.rows + 1 end
    if top == state.top then return select_index(sel) end
    state.sel, state.top = sel, top
    render()
end

-- Scrollbar: only the visible window of rows is built, so the bar is drawn
-- from widgets (Clay never runs custom :draw): spacer / thumb / spacer with
-- forced heights. Track height = height of the rows actually shown.
local ROW_TEXT_H, ROW_IMG_H, ROW_GAP = dpi(20) + dpi(6), dpi(36) + dpi(6), dpi(1)
local SB_W, SB_MIN = dpi(6), dpi(24)
local sb_drag   -- { y0, top0, per_px } while dragging the thumb
local pick_under_pointer

-- Scrolling (wheel / scrollbar) moves only the view; the selection then goes
-- to the row under the pointer (if any), never dragged along by the scroll.
-- Runs once scrolling settles: the layout must be refreshed first, or
-- find_widgets answers from the previous frame (stale row under the pointer).
local pick_timer
local function pick_now()
    if not (popup and popup.visible) or sb_drag then return end
    local m, bw = mouse.coords(), popup.border_width or 0
    local x, y = m.x - popup.x - bw, m.y - popup.y - bw
    if x < 0 or y < 0 or x >= popup.width or y >= popup.height then return end
    for _, f in ipairs(popup:find_widgets(x, y) or {}) do
        local idx = row_index[f.widget]
        if idx and idx >= state.top and idx < state.top + cfg.rows then
            select_index(idx)
            return
        end
    end
end
pick_under_pointer = function()
    if pick_timer then pick_timer:again() return end
    pick_timer = gears.timer { timeout = 0.05, single_shot = true, autostart = true,
        callback = pick_now }
end
M._pick = function() pick_under_pointer() end   -- test hook

local set_top
local scroll_pending = false
M._scroll = function(d) set_top(state.top + d) end   -- test hook
set_top = function(top)
    local n = #state.shown
    top = math.max(1, math.min(math.floor(top + 0.5), math.max(1, n - cfg.rows + 1)))
    if top == state.top then return end
    state.top = top
    if scroll_pending then return end
    scroll_pending = true
    gears.timer.delayed_call(function()
        scroll_pending = false
        render()
        pick_under_pointer()
    end)
end

local function scrollbar(n, last)
    local h = 0
    for i = state.top, last do
        h = h + (state.shown[i].image and ROW_IMG_H or ROW_TEXT_H) + (i > state.top and ROW_GAP or 0)
    end
    local span = n - cfg.rows                       -- > 0 here
    local th   = math.max(SB_MIN, math.floor(h * cfg.rows / n))
    local free = math.max(h - th, 0)
    local y    = math.floor(free * (state.top - 1) / span + 0.5)
    local rr   = function(cr, w, hh) gears.shape.rounded_rect(cr, w, hh, SB_W / 2) end
    local above = wibox.widget { forced_height = y, forced_width = SB_W, widget = wibox.container.background }
    local below = wibox.widget { forced_height = free - y, forced_width = SB_W, widget = wibox.container.background }
    local thumb = wibox.widget {
        forced_height = th, forced_width = SB_W, shape = rr,
        bg = sb_drag and C.accent or C.label, widget = wibox.container.background,
    }
    above:buttons(awful.button({}, 1, function() set_top(state.top - cfg.rows) end))
    below:buttons(awful.button({}, 1, function() set_top(state.top + cfg.rows) end))
    thumb:connect_signal("mouse::enter", function() if not sb_drag then thumb.bg = C.value end end)
    thumb:connect_signal("mouse::leave", function() if not sb_drag then thumb.bg = C.label end end)
    thumb:buttons(awful.button({}, 1, function()
        if free <= 0 then return end
        sb_drag = { y0 = mouse.coords().y, top0 = state.top, per_px = span / free }
        render()
        mousegrabber.run(function(m)
            if not m.buttons[1] or not (popup and popup.visible) then
                sb_drag = nil
                render()
                pick_under_pointer()
                return false
            end
            set_top(sb_drag.top0 + (m.y - sb_drag.y0) * sb_drag.per_px)
            return true
        end, "sb_v_double_arrow")
    end))
    return wibox.widget {
        { above, thumb, below, layout = wibox.layout.fixed.vertical },
        bg = C.sel, shape = rr, forced_width = SB_W, widget = wibox.container.background,
    }
end

render = function()
    if not popup then return end
    local n = #state.shown
    state.top = math.max(1, math.min(state.top, math.max(1, n - cfg.rows + 1)))

    local list = wibox.layout.fixed.vertical()
    list.spacing = dpi(1)
    local last = math.min(n, state.top + cfg.rows - 1)
    for i = state.top, last do
        list:add(make_row(state.shown[i], i, i == state.sel))
    end
    local body = list
    if n > cfg.rows then
        body = wibox.widget {
            { list, strategy = "exact", width = cfg.width - dpi(20) - SB_W - dpi(6),
              widget = wibox.container.constraint },
            { scrollbar(n, last), valign = "top", widget = wibox.container.place },
            spacing = dpi(6),
            layout  = wibox.layout.fixed.horizontal,
        }
    end
    if n == 0 then
        list:add(wibox.widget {
            markup = string.format('<span color="%s">%s</span>', C.label,
                #state.items == 0 and "Clipboard history is empty" or "No matches"),
            align = "center", forced_height = dpi(40), widget = wibox.widget.textbox,
        })
    end

    local query = state.query == ""
        and string.format('<span color="%s">Type to search…</span>', C.label)
        or  string.format('<span color="%s">%s</span>▏', C.match, esc(state.query))
    counter_tb = wibox.widget { markup = counter_markup(), widget = wibox.widget.textbox }
    popup.widget = wibox.widget {
        {
            {
                {
                    markup = query,
                    widget = wibox.widget.textbox,
                },
                nil,
                counter_tb,
                layout = wibox.layout.align.horizontal,
            },
            {
                orientation = "horizontal", forced_height = dpi(9),
                color = C.sel, thickness = dpi(1), widget = wibox.widget.separator,
            },
            body,
            {
                markup = string.format('<span color="%s" size="small">↵ copy · Del remove · Ctrl+U clear · Esc close</span>', C.label),
                align  = "center",
                widget = wibox.widget.textbox,
            },
            spacing = dpi(6),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(10),
        widget  = wibox.container.margin,
    }
end

local function on_key(mods, key)
    local ctrl, alt = false, false
    for _, m in ipairs(mods) do
        if m == "Control" then ctrl = true elseif m == "Mod1" then alt = true end
    end
    -- ru layout: Ctrl/Alt shortcuts by key position; plain typing stays Cyrillic
    if ctrl or alt then key = require("kbfix").latin(key) end
    if key == "F3" and alt then return close() end
    if key == "Escape" or (ctrl and (key == "g" or key == "bracketleft")) then return close() end
    if key == "Return" or key == "KP_Enter" then return choose(state.shown[state.sel]) end
    if key == "Up"   or (ctrl and key == "p") or key == "ISO_Left_Tab" then return move(-1) end
    if key == "Down" or (ctrl and key == "n") or key == "Tab" then return move(1) end
    if key == "Prior" then return move(-cfg.rows) end
    if key == "Next"  then return move(cfg.rows) end
    if key == "Delete" then
        local item = state.shown[state.sel]
        if item then delete(item, function()
            for i, it in ipairs(state.items) do if it == item then table.remove(state.items, i) break end end
            apply_filter(); render()
        end) end
        return
    end
    if key == "BackSpace" then
        state.query = ctrl and "" or utf8_drop_last(state.query)
        apply_filter(); return render()
    end
    if ctrl and key == "u" then state.query = ""; apply_filter(); return render() end
    if ctrl or alt then return end
    if key == "space" then key = " " end
    if ulen(key) == 1 then
        state.query = state.query .. key
        state.sel = 1
        apply_filter(); render()
    end
end

M._key = function(mods, key) on_key(mods, key) end   -- test hook
M._state = state
M._grabber = function() return grabber end

function M.toggle()
    if popup and popup.visible then return close() end
    local s = mouse.screen or awful.screen.focused()
    if not popup then
        popup = awful.popup {
            widget        = wibox.widget.textbox(),
            ontop         = true,
            visible       = false,
            minimum_width = cfg.width,
            maximum_width = cfg.width,
            bg            = beautiful.bg_normal,
            border_width  = dpi(2),
            border_color  = C.accent,
            shape         = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        popup:buttons(gears.table.join(
            awful.button({}, 4, function() set_top(state.top - cfg.wheel_step) end),
            awful.button({}, 5, function() set_top(state.top + cfg.wheel_step) end)
        ))
    end
    state.query, state.sel, state.top = "", 1, 1
    fetch(function(items)
        state.items = items
        apply_filter()
        render()
        -- opens at the pointer (top-left corner), kept on the pointer's
        -- screen, same as the app launcher (launcher.lua)
        local function place()
            local m, wa = mouse.coords(), s.workarea
            local bw = popup.border_width or 0
            local w = cfg.width + 2 * bw
            local h = (popup.height > 1 and popup.height or dpi(560)) + 2 * bw
            popup.x = math.max(wa.x, math.min(m.x, wa.x + wa.width - w))
            popup.y = math.max(wa.y, math.min(m.y, wa.y + wa.height - h))
        end
        popup.screen = s
        place()
        popup.visible = true
        -- re-clamp once the real height is known
        gears.timer.delayed_call(function() if popup.visible then place() end end)
        grabber = awful.keygrabber {
            autostart = true,
            keypressed_callback = function(_, mods, key)
                stop_repeat()
                on_key(mods, key)
                if REPEATABLE[key] and popup and popup.visible then
                    local ctrl = false
                    for _, m in ipairs(mods) do if m == "Control" then ctrl = true end end
                    if (key ~= "n" and key ~= "p") or ctrl then start_repeat(mods, key, on_key) end
                end
            end,
            keyreleased_callback = function(_, _, key)
                if key == rep.key then stop_repeat() end
            end,
            stop_callback = function() stop_repeat(); if popup then popup.visible = false end end,
        }
    end)
end

-- ------------------------------------------------------------------
-- Alt+1 / Alt+3: step through history without opening the picker
-- ------------------------------------------------------------------
local cycle = { items = nil, pos = 1, timer = nil, notif = nil }

local function cycle_show(item, pos, total)
    local text = item.image and string.format("[image %s %s]", item.mime, item.dims)
        or utf8_trunc(item.preview, cfg.preview)
    local args = {
        title   = string.format("Clipboard %d/%d", pos, total),
        message = text,
        timeout = 2,
        app_name = "clipboard",
    }
    if cycle.notif then
        cycle.notif.title, cycle.notif.message = args.title, args.message
        cycle.notif:reset_timeout(2)
    else
        local n = naughty.notification(args)
        cycle.notif = n
        n:connect_signal("destroyed", function() if cycle.notif == n then cycle.notif = nil end end)
    end
end

local function cycle_step(delta)
    local function go()
        local n = #cycle.items
        if n == 0 then return end
        cycle.pos = math.min(math.max(cycle.pos + delta, 1), n)
        local item = cycle.items[cycle.pos]
        copy(item)
        cycle_show(item, cycle.pos, n)
        if cycle.timer then cycle.timer:again() else
            cycle.timer = gears.timer.start_new(cfg.cycle_timeout, function()
                cycle.items, cycle.timer = nil, nil
                return false
            end)
        end
    end
    if cycle.items then return go() end
    fetch(function(items)
        cycle.items, cycle.pos = items, 1   -- position 1 = current clipboard
        go()
    end)
end

function M.prev_entry() cycle_step(1) end    -- older
function M.next_entry() cycle_step(-1) end   -- newer

function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    M.start_watchers()
end

return M
