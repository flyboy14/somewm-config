-- sessionhistory.lua: searchable list of closed sessions, shared by claude.lua
-- (Mod4+Shift+a) and chatgpt.lua (Mod4+Shift+g); also "History" in their panels.
--
--   type            filter by title, folder and anything you asked in it
--   Enter / click   reopen in a terminal, in the session's own folder
--   Ctrl+O / middle click  continue a copy in the other assistant
--   Ctrl+C / right click   copy the resume command
--   Up/Down, PgUp/PgDn, wheel   move · Ctrl+U clear · Esc close
--
--   local history = require("sessionhistory").new {
--       title   = "Claude",
--       helper  = { "claude-history.py" },     -- argv; prints the list as TSV
--       command = function(id) return "claude --resume " .. id end,
--       other   = "ChatGPT", hand_over = function(id) end,   -- Ctrl+O (optional)
--       running = function() return { [id] = true } end,   -- left out (optional)
--   }
--   history.toggle()
--
-- Helper lines, newest first: id, last activity (epoch), t|v (terminal /
-- VS Code), folder, title, last prompt, all prompts ("-" = none).

local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local dpi       = beautiful.xresources.apply_dpi
local GLib      = require("lgi").GLib
local ui        = require("ui")

local P = ui.C
local esc = gears.string.xml_escape

local HOME = os.getenv("HOME")

local function new(args)
local M = {}
local cfg = { title = "", terminal = "tilix", rows = 10, width = dpi(680), wheel_step = 3,
    running = function() return {} end }
for k, v in pairs(args) do cfg[k] = v end

local state = { items = {}, shown = {}, query = "", sel = 1, top = 1, loading = false }
local popup, grabber, render
local row_of = {}        -- index -> row widget of the current render
local pointer            -- pointer position at the last key press / redraw

ui.on_accent(function(col) if popup then popup.border_color = col end end)

local function span(color, s, small)
    return string.format('<span foreground="%s"%s>%s</span>', color, small and ' size="small"' or "", esc(s))
end
local function text(markup, args)
    local w = { markup = markup, widget = wibox.widget.textbox }
    for k, v in pairs(args or {}) do w[k] = v end
    return wibox.widget(w)
end
local function short(p)
    if p == HOME then return "~" end
    return p:sub(1, #HOME + 1) == HOME .. "/" and "~" .. p:sub(#HOME + 1) or p
end
local function when(at)
    local day = os.date("%F", at)
    if day == os.date("%F") then return os.date("%H:%M", at) end
    if day == os.date("%F", os.time() - 86400) then return "yesterday " .. os.date("%H:%M", at) end
    return os.date("%b %d %H:%M", at)
end
local function ulen(s) return GLib.utf8_validate(s, -1) and GLib.utf8_strlen(s, -1) or nil end

local function parse(out)
    local list, running = {}, cfg.running()
    for line in out:gmatch("[^\n]+") do
        local id, at, kind, cwd, title, last, all =
            line:match("^([^\t]+)\t(%d+)\t(%a)\t([^\t]+)\t([^\t]+)\t([^\t]+)\t(.+)$")
        if id and id:match("^[%x%-]+$") and not running[id] then
            list[#list + 1] = {
                id = id, at = tonumber(at), vscode = kind == "v", cwd = cwd, title = title, last = last,
                key = GLib.utf8_casefold(title .. " " .. short(cwd) .. " " .. all .. " " .. last, -1),
            }
        end
    end
    return list
end

-- every typed word must occur somewhere in the session
local function apply_filter()
    local words = {}
    for w in GLib.utf8_casefold(state.query, -1):gmatch("%S+") do words[#words + 1] = w end
    state.shown = {}
    for _, it in ipairs(state.items) do
        local ok = true
        for _, w in ipairs(words) do ok = ok and it.key:find(w, 1, true) ~= nil end
        if ok then state.shown[#state.shown + 1] = it end
    end
    state.sel, state.top = 1, 1
end

local rep = {}   -- key repeat: somewm doesn't repeat keys for keygrabbers
local function stop_repeat()
    if rep.delay then rep.delay:stop() end
    if rep.tick then rep.tick:stop() end
    rep = {}
end

local function close()
    stop_repeat()
    if grabber then grabber:stop() end
    if popup then popup.visible = false end
end

local function command(it) return cfg.command(it.id) end

local function open(it)
    if not it then return end
    close()
    if not gears.filesystem.dir_readable(it.cwd) then
        naughty.notification { title = "Can't reopen this session",
            message = esc("Its folder no longer exists: " .. short(it.cwd)) }
        return
    end
    awful.spawn({ cfg.terminal, "--working-directory=" .. it.cwd, "-e", command(it) })
end

local function copy(it)
    if not it then return end
    close()
    awful.spawn({ "wl-copy", "--", "cd " .. ui.shq(it.cwd) .. " && " .. command(it) })
end

local function hand_over(it)
    if not it or not cfg.hand_over then return end
    close()
    cfg.hand_over(it.id)
end

local counter
local function counter_markup()
    local n = #state.shown
    return span(P.dim, string.format("%d / %d", n == 0 and 0 or state.sel, n))
end

local function select_index(i)
    if row_of[state.sel] then row_of[state.sel].bg = nil end
    state.sel = i
    if row_of[i] then row_of[i].bg = P.bg1 end
    if counter then counter.markup = counter_markup() end
end

local function scroll(delta)
    local top = math.max(1, math.min(state.top + delta, #state.shown - cfg.rows + 1))
    if top == state.top then return end
    state.top = top
    state.sel = math.max(top, math.min(state.sel, top + cfg.rows - 1))
    render()
end

local function move(delta)
    if #state.shown == 0 then return end
    local sel = math.max(1, math.min(state.sel + delta, #state.shown))
    local top = math.max(sel - cfg.rows + 1, math.min(state.top, sel))
    if top == state.top then return select_index(sel) end
    state.sel, state.top = sel, top
    render()
end

local function make_row(it, i)
    local sub = short(it.cwd) .. (it.vscode and " · VS Code" or "")
    if it.last ~= "-" then sub = sub .. " · " .. it.last end
    local row = wibox.widget {
        {
            {
                nil,
                text(span(P.fg, it.title), { ellipsize = "end" }),
                { text(span(P.dim, when(it.at), true)), left = dpi(10), widget = wibox.container.margin },
                layout = wibox.layout.align.horizontal,
            },
            text(span(P.dim, sub, true), { ellipsize = "end", wrap = "char", forced_height = dpi(17) }),
            spacing = dpi(1), layout = wibox.layout.fixed.vertical,
        },
        left = dpi(10), right = dpi(10), top = dpi(5), bottom = dpi(5), widget = wibox.container.margin,
    }
    row = wibox.widget {
        row, bg = i == state.sel and P.bg1 or nil,
        shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    row:connect_signal("mouse::enter", function()
        -- rows sliding under a still pointer must not steal the selection
        local m = mouse.coords()
        if pointer and m.x == pointer.x and m.y == pointer.y then return end
        select_index(i)
    end)
    row:buttons {
        awful.button({}, 1, function() open(it) end),
        awful.button({}, 2, function() hand_over(it) end),
        awful.button({}, 3, function() copy(it) end),
    }
    return row
end

render = function()
    if not popup then return end
    local m = mouse.coords()
    pointer = { x = m.x, y = m.y }
    row_of = {}
    local list = wibox.widget { spacing = dpi(1), layout = wibox.layout.fixed.vertical }
    for i = state.top, math.min(#state.shown, state.top + cfg.rows - 1) do
        row_of[i] = make_row(state.shown[i], i)
        list:add(row_of[i])
    end
    if #state.shown == 0 then
        list:add(text(span(P.dim, state.loading and "Loading…"
            or #state.items == 0 and "No closed sessions" or "No matches"),
            { halign = "center", forced_height = dpi(40) }))
    end
    counter = text(counter_markup())
    popup.widget = wibox.widget {
        {
            {
                text(state.query == "" and span(P.dim, "Search closed " .. cfg.title .. " sessions…")
                    or span(P.accent, state.query) .. "▏"),
                nil, counter,
                layout = wibox.layout.align.horizontal,
            },
            { bg = P.bg1, forced_height = dpi(1), widget = wibox.container.background },
            list,
            text(span(P.dim, "↵ reopen · " .. (cfg.hand_over and "Ctrl+O continue in " .. cfg.other .. " · " or "")
                .. "Ctrl+C copy command · Ctrl+U clear · Esc close", true), { halign = "center" }),
            spacing = dpi(8), layout = wibox.layout.fixed.vertical,
        },
        margins = dpi(10), widget = wibox.container.margin,
    }
end

local function search(q)
    state.query = q
    apply_filter()
    render()
end

local function on_key(mods, key)
    local ctrl, other = false, false
    for _, m in ipairs(mods) do
        if m == "Control" then ctrl = true elseif m == "Mod1" or m == "Mod4" then other = true end
    end
    local m = mouse.coords()
    pointer = { x = m.x, y = m.y }
    if ctrl or other then key = require("kbfix").latin(key) end
    if key == "Escape" then return close() end
    if other then return end
    local it = state.shown[state.sel]
    if key == "Return" or key == "KP_Enter" then return open(it) end
    if key == "Up"   or key == "ISO_Left_Tab" or (ctrl and key == "p") then return move(-1) end
    if key == "Down" or key == "Tab"          or (ctrl and key == "n") then return move(1) end
    if key == "Prior" then return move(-cfg.rows) end
    if key == "Next"  then return move(cfg.rows) end
    if key == "BackSpace" then
        local n = ulen(state.query) or 0
        return search((ctrl or n == 0) and "" or GLib.utf8_substring(state.query, 0, n - 1))
    end
    if ctrl then
        if key == "u" then return search("") end
        if key == "c" then return copy(it) end
        if key == "o" then return hand_over(it) end
        return
    end
    if key == "space" then key = " " end
    if ulen(key) == 1 then search(state.query .. key) end
end

local REPEAT = { Up = true, Down = true, Prior = true, Next = true, Tab = true, BackSpace = true }
local function start_repeat(mods, key)
    local input = awful.input or {}
    local rate = tonumber(input.keyboard_repeat_rate) or 25
    if rate <= 0 then return end
    local this = { key = key }
    rep = this
    this.delay = gears.timer.start_new((tonumber(input.keyboard_repeat_delay) or 500) / 1000, function()
        if rep == this then
            this.tick = gears.timer { timeout = 1 / rate, autostart = true, callback = function()
                if rep == this and popup.visible then on_key(mods, key) else this.tick:stop() end
            end }
        end
        return false
    end)
end

function M.toggle()
    if popup and popup.visible then return close() end
    if not popup then
        popup = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            minimum_width = cfg.width, maximum_width = cfg.width,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = P.accent,
            shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        popup:buttons {
            awful.button({}, 4, function() scroll(-cfg.wheel_step) end),
            awful.button({}, 5, function() scroll(cfg.wheel_step) end),
        }
        require("escclose").register(popup, close)
    end
    state.items, state.loading = {}, true
    search("")
    local s = awful.screen.focused()
    local wa = s.workarea
    popup.screen = s
    popup.x = wa.x + math.floor((wa.width - cfg.width - 2 * popup.border_width) / 2)
    popup.y = wa.y + math.floor(wa.height * 0.12)
    popup.visible = true
    grabber = awful.keygrabber {
        autostart = true,
        keypressed_callback = function(_, mods, key)
            stop_repeat()
            on_key(mods, key)
            if REPEAT[key] and popup.visible then start_repeat(mods, key) end
        end,
        keyreleased_callback = function(_, _, key) if key == rep.key then stop_repeat() end end,
        stop_callback = function() stop_repeat(); popup.visible = false end,
    }
    awful.spawn.easy_async(cfg.helper, function(out, err, _, code)
        state.loading = false
        if code ~= 0 then
            naughty.notification { title = cfg.title .. " history failed", message = esc(err:sub(-300)) }
        end
        state.items = parse(out)
        if popup.visible then search(state.query) end   -- keeps what was typed meanwhile
    end)
end

awesome.connect_signal("exit", function() stop_repeat(); if popup then popup.visible = false end end)

M._key, M._state, M._cfg = on_key, state, cfg   -- test hooks
return M
end

return { new = new }
