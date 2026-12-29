-- launcher.lua: native app launcher (a tap of Win, winkey.lua), same engine/feel as the
-- clipboard picker: wheel/scrollbar move only the view, the highlight follows
-- the pointer, keyboard keeps the selection visible.
--   require("launcher").toggle()
-- Opens centred near the top of the focused screen, above every window, and
-- owns the keyboard until it is closed. The pointer is left where it is;
-- hovering windows doesn't focus them meanwhile (rc.lua mouse::enter).
-- Apps come from Gio (installed .desktop files, NoDisplay/OnlyShowIn honoured),
-- icons from cfg.icon_theme (then hicolor). Usage counts live in
-- ~/.cache/somewm/launcher-history (seeded once from rofi's drun cache) and
-- put frequently launched apps first. Running apps (a window is open) are
-- marked with a dot and their workspaces and come before the others; while searching, only among
-- equally good matches.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local lgi       = require("lgi")
local Gio, GLib = lgi.Gio, lgi.GLib
local dpi       = beautiful.xresources.apply_dpi
local mousewarp = require("mousewarp")

local M = {}

local cfg = {
    rows       = 9,
    width      = dpi(560),
    wheel_step = 1,     -- rows per mouse-wheel notch
    icon       = dpi(22),
    icon_theme = "zafiro-dark",
    terminal   = { gears.filesystem.get_configuration_dir() .. "footmux", "-e" },
}

local P = require("ui").C
local C = { label = P.dim, value = P.fg, accent = P.accent, sel = P.bg1, match = P.yellow }
require("ui").bind(C, "accent")

local CACHE = (os.getenv("XDG_CACHE_HOME") or os.getenv("HOME") .. "/.cache")
local HIST  = CACHE .. "/somewm/launcher-history"

-- ------------------------------------------------------------------
-- Usage history: "count<TAB>desktop-id" per line
-- ------------------------------------------------------------------
local hist

local function load_hist()
    if hist then return hist end
    hist = {}
    local f = io.open(HIST, "r")
    if f then
        for line in f:lines() do
            local n, id = line:match("^(%d+)\t(.+)$")
            if id then hist[id] = tonumber(n) end
        end
        f:close()
    else
        -- first run: inherit rofi's drun counts ("N id.desktop")
        local r = io.open(CACHE .. "/rofi3.druncache", "r")
        if r then
            for line in r:lines() do
                local n, id = line:match("^(%d+) (.+)$")
                if id then hist[id] = tonumber(n) + 1 end
            end
            r:close()
        end
    end
    return hist
end

local function save_hist()
    os.execute("mkdir -p '" .. CACHE .. "/somewm'")
    local f = io.open(HIST, "w")
    if not f then return end
    for id, n in pairs(hist) do f:write(n, "\t", id, "\n") end
    f:close()
end

-- ------------------------------------------------------------------
-- Apps
-- ------------------------------------------------------------------
local function fold(s) return GLib.utf8_casefold(s or "", -1) end

local function list_apps()
    local h, items = load_hist(), {}
    for _, a in ipairs(Gio.AppInfo.get_all()) do
        if a:should_show() then
            local id = a:get_id() or ""
            local name = a:get_display_name() or a:get_name() or id
            local extra = {}
            if a.get_generic_name then extra[#extra + 1] = a:get_generic_name() end
            if a.get_keywords then
                for _, k in ipairs(a:get_keywords() or {}) do extra[#extra + 1] = k end
            end
            extra[#extra + 1] = (a:get_executable() or ""):match("[^/]+$")
            local icon = a:get_icon()
            items[#items + 1] = {
                app   = a, id = id, name = name,
                fname = fold(name), fextra = fold(table.concat(extra, " ")),
                icon  = icon and icon:to_string() or nil,
                uses  = h[id] or 0,
            }
        end
    end
    return items
end

-- Lower is better: name prefix < word prefix < substring < other fields.
local function score(it, q)
    if q == "" then return 0 end
    local p = it.fname:find(q, 1, true)
    if p == 1 then return 0 end
    if p and it.fname:sub(p - 1, p - 1):match("[%s%-_.]") then return 1 end
    if p then return 2 end
    if it.fextra:find(q, 1, true) then return 3 end
    return nil
end

-- Window keys of a desktop app, matched EXACTLY (lowercased) against a
-- window's class/instance: desktop id, its last dotted part
-- (com.gexperts.Tilix -> tilix), StartupWMClass, executable name. Wrapper
-- executables say nothing about the window and are skipped.
local WRAPPERS = { env = true, sh = true, bash = true, flatpak = true, snap = true,
    python = true, python3 = true, java = true, electron = true, ["gtk-launch"] = true }
local GENERIC = { desktop = true, app = true, client = true, gui = true, main = true }
local function window_keys(a, id)
    local keys = {}
    local base = (id or ""):gsub("%.desktop$", ""):lower()
    if base ~= "" then
        keys[base] = true
        local last = base:match("([^.]+)$")
        if not GENERIC[last] then keys[last] = true end   -- org.telegram.desktop -> not "desktop"
    end
    local ok, wm = pcall(function() return a:get_startup_wm_class() end)
    if ok and wm and wm ~= "" then keys[wm:lower()] = true end
    local exe = a.get_executable and a:get_executable()
    exe = exe and exe:match("([^/]+)$")
    if exe and not WRAPPERS[exe:lower()] then keys[exe:lower()] = true end
    return keys
end

-- Set it.running on every app that has an open window (the same windows
-- run-or-raise would focus), and it.where: their workspaces, in bar order.
local function mark_running(items)
    local open = {}   -- window key -> list of tags
    for _, c in ipairs(client.get()) do
        if c.valid and not c.skip_taskbar then
            local keys = {}
            for _, k in ipairs { c.class or "", c.instance or "" } do
                if k ~= "" then keys[k:lower()] = true end
            end
            for k in pairs(keys) do
                open[k] = open[k] or {}
                table.insert(open[k], c.first_tag or false)
            end
        end
    end
    for _, it in ipairs(items) do
        local tags, seen = {}, {}
        it.running = false
        for k in pairs(window_keys(it.app, it.id)) do
            for _, t in ipairs(open[k] or {}) do
                it.running = true
                if t and not seen[t.name] then seen[t.name] = true; tags[#tags + 1] = t end
            end
        end
        table.sort(tags, function(x, y) return x.index < y.index end)
        for i, t in ipairs(tags) do tags[i] = t.name end
        it.where = #tags > 0 and table.concat(tags, ", ") or nil
    end
    return items
end

local function launch(it)
    local a = it.app
    local cmd = (a.get_commandline and a:get_commandline()) or a:get_executable()
    if not cmd then return end
    cmd = cmd:gsub("%%[fFuUdDnNickvm]", ""):gsub("%%%%", "%%"):gsub("%s+$", "")
    -- get_boolean raises when the key is absent (most apps)
    local ok, term = pcall(function() return a:get_boolean("Terminal") end)
    term = ok and term
    if term then
        -- terminal apps: the window is the terminal's, nothing to raise
        pcall(function() require("workspaces").note_launch() end)
        local argv = gears.table.clone(cfg.terminal)
        argv[#argv + 1] = cmd
        awful.spawn(argv)
    else
        -- run-or-raise: an open window of this app is focused (cycling through
        -- several, switching workspace); otherwise it's started
        local keys = window_keys(a, it.id)
        require("runorraise").run_or_raise(cmd, function(c)
            return keys[(c.class or ""):lower()] or keys[(c.instance or ""):lower()] or false
        end)
    end
    hist[it.id] = (hist[it.id] or 0) + 1
    save_hist()
end

-- ------------------------------------------------------------------
-- Icons: resolved once per name, pre-scaled once (no per-frame scaling).
-- Searching the themes takes seconds in total, so icon-paths.py does it in a
-- process of its own; M.preload() then loads the files one by one between
-- frames, long before the first open. A row whose icon isn't there yet shows
-- none and gets it as soon as it is loaded.
-- ------------------------------------------------------------------
local icon_surf = {}   -- name -> scaled surface, false = no icon
local icon_path = {}   -- name -> file, false = not found; nil = not searched yet

local function load_icon(name)
    if not name then return nil end
    if icon_surf[name] ~= nil then return icon_surf[name] or nil end
    local path = icon_path[name]
    if name:sub(1, 1) == "/" then path = gears.filesystem.file_readable(name) and name or false end
    if path == nil then return nil end
    local small = false
    local src = path and gears.surface.load_uncached_silently(path, false)
    if src then
        local cairo = lgi.cairo
        local sw, sh = gears.surface.get_size(src)
        if sw > 0 and sh > 0 then
            local k = math.min(cfg.icon / sw, cfg.icon / sh)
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
    icon_surf[name] = small
    return small or nil
end

-- ------------------------------------------------------------------
-- Popup
-- ------------------------------------------------------------------
local state = { items = {}, shown = {}, query = "", sel = 1, top = 1 }
local popup, grabber
require("ui").on_accent(function(col) if popup then popup.border_color = col end end)

local function esc(s) return gears.string.xml_escape(s) end
local function ulen(s)
    if not GLib.utf8_validate(s, -1) then return nil end
    return GLib.utf8_strlen(s, -1)
end
local function utf8_drop_last(s)
    local len = ulen(s)
    if not len or len == 0 then return "" end
    return GLib.utf8_substring(s, 0, len - 1)
end

local row_index = setmetatable({}, { __mode = "k" })
local row_cache = {}

local queue, queue_timer = {}, nil
local function load_next()
    local name = table.remove(queue, 1)
    if not name then queue_timer:stop(); return end
    if icon_surf[name] ~= nil then return end
    local surf = load_icon(name)
    if not (surf and popup and popup.visible) then return end
    for it, row in pairs(row_cache) do
        if it.icon == name then row._icon.image = surf end
    end
end
queue_timer = gears.timer { timeout = 0.02, callback = load_next }

local searching = false
function M.preload(items)
    if searching then return end
    local cmd = { "python3", gears.filesystem.get_configuration_dir() .. "icon-paths.py",
        cfg.icon_theme, tostring(cfg.icon) }
    local fixed, seen = #cmd, {}
    queue = {}
    for _, it in ipairs(items or list_apps()) do
        local n = it.icon
        if n and not seen[n] and icon_surf[n] == nil then
            seen[n] = true
            queue[#queue + 1] = n
            if n:sub(1, 1) ~= "/" and icon_path[n] == nil then cmd[#cmd + 1] = n end
        end
    end
    if #queue == 0 then return end
    if #cmd == fixed then queue_timer:again(); return end
    searching = true
    awful.spawn.easy_async(cmd, function(out)
        searching = false
        for n, p in out:gmatch("([^\n\t]+)\t([^\n]*)\n") do icon_path[n] = p ~= "" and p or false end
        queue_timer:again()
    end)
end
local counter_tb
local render, set_top, pick_under_pointer
local sb_drag, scroll_pending = nil, false

local function apply_filter()
    local q = fold(state.query)
    local shown = {}
    for _, it in ipairs(state.items) do
        local sc = score(it, q)
        if sc then it._score = sc; shown[#shown + 1] = it end
    end
    table.sort(shown, function(a, b)
        if a._score ~= b._score then return a._score < b._score end
        if a.running ~= b.running then return a.running end
        if a.uses ~= b.uses then return a.uses > b.uses end
        return a.fname < b.fname
    end)
    state.shown = shown
    row_cache = {}
    state.sel, state.top = 1, 1
end

local function close()
    if grabber then grabber:stop() end
    if popup then popup.visible = false end
end

local function choose(it)
    if not it then return end
    close()
    launch(it)
end

local function counter_markup()
    local n = #state.shown
    return string.format('<span color="%s">%d / %d</span>', C.label, n == 0 and 0 or state.sel, n)
end

local function name_markup(it, selected)
    return string.format('<span color="%s">%s</span>', selected and C.accent or C.value, esc(it.name))
        .. (it.running and string.format('  <span color="%s">●</span>', C.accent) or "")
end

local function paint_row(row, selected)
    row.bg = selected and C.sel or nil
    row._text.markup = name_markup(row._item, selected)
end

local function select_index(i)
    if i == state.sel then return end
    local old = state.shown[state.sel] and row_cache[state.shown[state.sel]]
    if old then paint_row(old, false) end
    state.sel = i
    local new = state.shown[i] and row_cache[state.shown[i]]
    if new then paint_row(new, true) end
    if counter_tb then counter_tb.markup = counter_markup() end
end

local ROW_H, ROW_GAP = dpi(22) + 2 * dpi(6), dpi(2)

local function make_row(it, index, selected)
    local cached = row_cache[it]
    if cached then paint_row(cached, selected); return cached end
    local icon = wibox.widget {
        image = load_icon(it.icon), resize = true,
        forced_width = cfg.icon, forced_height = cfg.icon,
        valign = "center", widget = wibox.widget.imagebox,
    }
    local text = wibox.widget {
        markup = name_markup(it, selected), ellipsize = "end",
        forced_height = dpi(22), valign = "center", widget = wibox.widget.textbox,
    }
    local row = wibox.widget {
        {
            {
                {
                    icon,
                    text,
                    spacing = dpi(10),
                    layout  = wibox.layout.fixed.horizontal,
                },
                nil,
                it.where and {   -- workspace(s) of a running app, right-aligned
                    markup = string.format('<span color="%s">%s</span>', C.label, esc(it.where)),
                    forced_height = dpi(22), valign = "center", widget = wibox.widget.textbox,
                } or nil,
                layout = wibox.layout.align.horizontal,
            },
            left = dpi(10), right = dpi(10), top = dpi(6), bottom = dpi(6),
            widget = wibox.container.margin,
        },
        bg     = selected and C.sel or nil,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    row._text, row._item, row._icon = text, it, icon
    row_index[row] = index
    row_cache[it] = row
    row:connect_signal("mouse::enter", function()
        if not mousewarp.resting() then select_index(index) end
    end)
    row:buttons(awful.button({}, 1, function() choose(it) end))   -- single click runs
    return row
end

local function move(delta)
    local n = #state.shown
    if n == 0 then return end
    local sel = math.min(math.max(state.sel + delta, 1), n)
    local top = state.top
    if sel < top then top = sel end
    if sel >= top + cfg.rows then top = sel - cfg.rows + 1 end
    if top == state.top then return select_index(sel) end
    state.sel, state.top = sel, top
    render()
end

-- Highlight = row under the pointer, once the layout after a scroll settled
-- (find_widgets right after a render still answers from the previous frame).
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
    pick_timer = gears.timer { timeout = 0.05, single_shot = true, autostart = true, callback = pick_now }
end

-- Scrolling moves only the view; one render per main-loop pass.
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

local SB_W, SB_MIN = dpi(6), dpi(24)

local function scrollbar(n, last)
    local rows = last - state.top + 1
    local h = rows * ROW_H + (rows - 1) * ROW_GAP
    local span = n - cfg.rows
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
    list.spacing = ROW_GAP
    local last = math.min(n, state.top + cfg.rows - 1)
    for i = state.top, last do
        list:add(make_row(state.shown[i], i, i == state.sel))
    end
    if n == 0 then
        list:add(wibox.widget {
            markup = string.format('<span color="%s">No matching apps</span>', C.label),
            halign = "center", forced_height = dpi(40), widget = wibox.widget.textbox,
        })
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
    local query = state.query == ""
        and string.format('<span color="%s">Search apps</span>', C.label)
        or  string.format('<span color="%s">%s</span>▏', C.value, esc(state.query))
    counter_tb = wibox.widget { markup = counter_markup(), widget = wibox.widget.textbox }
    local header = wibox.widget {
        {
            {
                {
                    {
                        markup = string.format('<span color="%s">&gt;</span>', C.accent),
                        widget = wibox.widget.textbox,
                    },
                    { markup = query, widget = wibox.widget.textbox },
                    spacing = dpi(8),
                    layout  = wibox.layout.fixed.horizontal,
                },
                nil,
                counter_tb,
                layout = wibox.layout.align.horizontal,
            },
            left = dpi(10), right = dpi(10), top = dpi(8), bottom = dpi(8),
            widget = wibox.container.margin,
        },
        bg = C.sel,
        shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    popup.widget = wibox.widget {
        {
            header,
            body,
            spacing = dpi(8),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(10),
        widget  = wibox.container.margin,
    }
end

-- ------------------------------------------------------------------
-- Keys (same repeat handling as the clipboard picker)
-- ------------------------------------------------------------------
local REPEATABLE = { Up = true, Down = true, Prior = true, Next = true,
    Tab = true, ISO_Left_Tab = true, BackSpace = true, n = true, p = true }
local rep = {}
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

-- The search always types English: under the ru layout each key counts as the
-- us key in the same position. The layout itself is not switched, so
-- kblayout.lua's per-app memory and the indicator stay as they are.
local PUNCT = { bracketleft = "[", bracketright = "]", semicolon = ";", apostrophe = "'",
    comma = ",", period = ".", grave = "`" }
local function english(key)
    if ulen(key) ~= 1 or #key == 1 then return key end   -- named key or already ASCII
    local l = require("kbfix").latin(GLib.utf8_strdown(key, -1))
    return PUNCT[l] or l
end

local function on_key(mods, key)
    mousewarp.rest()
    local ctrl, alt = false, false
    for _, m in ipairs(mods) do
        if m == "Control" then ctrl = true elseif m == "Mod1" then alt = true end
    end
    if ctrl or alt then key = require("kbfix").latin(key) end
    if key == "F2" and alt then return close() end
    if key == "Super_L" or key == "Super_R" then return close() end   -- Win tap toggles (winkey.lua)
    if key == "Escape" or (ctrl and (key == "g" or key == "bracketleft")) then return close() end
    if key == "Return" or key == "KP_Enter" then return choose(state.shown[state.sel]) end
    if key == "Up"   or (ctrl and key == "p") or key == "ISO_Left_Tab" then return move(-1) end
    if key == "Down" or (ctrl and key == "n") or key == "Tab" then return move(1) end
    if key == "Prior" then return move(-cfg.rows) end
    if key == "Next"  then return move(cfg.rows) end
    if key == "Home" and ctrl then return move(-#state.shown) end
    if key == "End"  and ctrl then return move(#state.shown) end
    if key == "BackSpace" then
        state.query = ctrl and "" or utf8_drop_last(state.query)
        apply_filter(); return render()
    end
    if ctrl and key == "u" then state.query = ""; apply_filter(); return render() end
    if ctrl or alt then return end
    if key == "space" then key = " " end
    key = english(key)
    if ulen(key) == 1 then
        state.query = state.query .. key
        apply_filter(); render()
    end
end

M._key = function(mods, key) on_key(mods, key) end   -- test hooks
M._scroll = function(d) set_top(state.top + d) end
M._state = state
function M._icons()   -- loaded, missing, waiting
    local ok, none = 0, 0
    for _, v in pairs(icon_surf) do if v then ok = ok + 1 else none = none + 1 end end
    return ok, none, #queue
end
function M.is_open() return popup ~= nil and popup.visible end
M._names = function(q)   -- names in list order for a query, running ones starred
    state.items, state.query = mark_running(list_apps()), q or ""
    apply_filter()
    local out = {}
    for i, it in ipairs(state.shown) do out[i] = (it.running and "*" or "") .. it.name .. (it.where and " (" .. it.where .. ")" or "") end
    state.query = ""
    return out
end

-- Fixed spot: centred, 12% down the focused screen (same as the clipboard picker).
local function place(s)
    local wa, bw = s.workarea, popup.border_width or 0
    popup.x = wa.x + math.floor((wa.width - cfg.width - 2 * bw) / 2)
    popup.y = wa.y + math.floor(wa.height * 0.12)
end

function M.toggle()
    if popup and popup.visible then return close() end
    local s = awful.screen.focused()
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
        mousewarp.hold(popup)   -- the pointer stays where it is
        popup:buttons(gears.table.join(
            awful.button({}, 4, function() set_top(state.top - cfg.wheel_step) end),
            awful.button({}, 5, function() set_top(state.top + cfg.wheel_step) end)
        ))
    end
    state.query = ""
    state.items = mark_running(list_apps())
    apply_filter()
    M.preload(state.shown)   -- only what is new since the last time
    render()
    popup.screen = s
    place(s)
    popup.visible = true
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
end

function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
end

return M
