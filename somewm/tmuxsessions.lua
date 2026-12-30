-- tmuxsessions.lua: tmux sessions left running after their window was closed.
--   * hidden while every session has a window and nothing has finished
--   * finished commands: a long one that ended in a tab you weren't looking at
--     (pane options @finished / @finished_cmd, set by a zsh precmd hook) shows
--     as a bubble under the icon until clicked or Esc, and stays in the list
--     until its tab has been looked at. Click = go to its pane, right click = dismiss.
--   * icon + count otherwise; click → list: row click reopens the session as
--     tabs of the open terminal (a new window if there is none), ✎ renames it, ✕ kills it,
--     "Attach all" reopens and "Kill all" kills every one listed. If something
--     other than a shell is running, killing takes a second click. The list
--     stays open until a click elsewhere or Esc.
-- Refreshed by tmux hooks (tmux.conf: client-attached, client-detached, ...
-- call M.refresh through somewm-client), with a slow poll as a fallback.
--   require("tmuxsessions").widget(wrap)   -- wrap(w) → outer widget (ui.hover)
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local ui        = require("ui")
local dpi       = beautiful.xresources.apply_dpi

local M = {}
local P = ui.C
local cfg = { poll = 60, row_width = dpi(320) }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, size, color) return ui.svg_icon(icon_dir .. name .. ".svg", size, color) end
local esc = gears.string.xml_escape
local HOME = os.getenv("HOME") or ""

local sessions = {}   -- detached ones: { id, name, cmd, path, title, panes, busy, activity }
local armed           -- what a second click kills: a session id or "all"
local outers = setmetatable({}, { __mode = "k" })
local parts = setmetatable({}, { __mode = "k" })   -- count textbox -> { icon, count } of a widget
local finished = {}   -- { key, pane, pid, code, took, at, cmd, tab, path }, newest first
local popup, render
local renaming          -- { id, box } while a name is being edited

-- ------------------------------------------------------------------ data
local SEP = "|:|"
local FORMAT = table.concat({ "#{session_id}", "#{session_attached}", "#{session_name}", "#{session_activity}",
    "#{&&:#{window_active},#{pane_active}}", "#{pane_current_command}", "#{pane_current_path}",
    "#{host}", "#{pane_title}",
    "#{pane_id}", "#{pane_pid}", "#{window_name}", "#{@finished}", "#{@finished_cmd}" }, SEP)
local SHELLS = { zsh = true, bash = true, sh = true, fish = true, dash = true }

local function split(line)
    local t, from = {}, 1
    while true do
        local a, b = line:find(SEP, from, true)
        if not a then t[#t + 1] = line:sub(from); return t end
        t[#t + 1] = line:sub(from, a - 1)
        from = b + 1
    end
end

local function parse(out)
    local by, list, done = {}, {}, {}
    for line in out:gmatch("[^\n]+") do
        local f = split(line)
        local code, took, at = (f[13] or ""):match("^(%d+) (%d+) (%d+)$")
        if code then
            done[#done + 1] = { key = f[10] .. " " .. at, pane = f[10], pid = tonumber(f[11]), tab = f[12], path = f[7],
                code = tonumber(code), took = tonumber(took), at = tonumber(at),
                cmd = table.concat(f, SEP, 14):gsub("%s+$", "") }
        end
        if #f >= 9 and f[2] == "0" then
            local s = by[f[1]]
            if not s then
                s = { id = f[1], name = f[3], activity = tonumber(f[4]) or 0, panes = 0 }
                by[s.id] = s
                list[#list + 1] = s
            end
            s.panes = s.panes + 1
            if not SHELLS[f[6]] then s.busy = s.busy or f[6] end
            if f[5] == "1" or not s.cmd then
                s.cmd, s.path = f[6], f[7]
                s.pane, s.pid = f[10], tonumber(f[11])
                s.title = f[9] ~= f[8] and f[9] or ""
            end
        end
    end
    table.sort(list, function(a, b)
        if a.activity ~= b.activity then return a.activity > b.activity end
        return a.id < b.id
    end)
    table.sort(done, function(a, b)
        if a.at ~= b.at then return a.at > b.at end
        return a.pane < b.pane
    end)
    return list, done
end

local function icon_color()
    local color = P.fg
    for _, f in ipairs(finished) do
        if f.code ~= 0 then return P.red end
        color = P.green
    end
    return color
end

local function update()
    for o in pairs(outers) do o.visible = #sessions + #finished > 0 end
    for count, img in pairs(parts) do
        count.text = tostring(#sessions)
        count.visible = #sessions > 0
        img.image = icon("terminal", dpi(16), icon_color())
    end
    if popup and popup.visible then
        if #sessions + #finished == 0 then popup.visible = false
        elseif not renaming then render() end   -- a redraw would drop the text being typed
    end
end

local seen              -- keys already announced; nil until the first scan
local bubble_update     -- forward decl

function M.refresh()
    -- -u: UTF-8 titles whatever locale the compositor was started with
    awful.spawn.easy_async({ "tmux", "-u", "list-panes", "-a", "-F", FORMAT }, function(out, _, _, code)
        if code == 0 then sessions, finished = parse(out) else sessions, finished = {}, {} end   -- no server
        local fresh, keys = {}, {}
        for _, f in ipairs(finished) do
            keys[f.key] = true
            if seen and not seen[f.key] then fresh[f.key] = true end
        end
        seen = keys
        update()
        bubble_update(fresh)
    end)
end

-- ------------------------------------------------------------------ actions
local function attach(s)
    if popup then popup.visible = false end
    require("claude").jump_tmux({ pid = s.pid, title = "" }, nil, s.pane)
end

-- Reopen every session as tabs of one window, in the order they were created,
-- and show the most recently used one.
local function attach_all()
    if #sessions == 0 then return end
    local last, list = sessions[1], { (table.unpack or unpack)(sessions) }
    if popup then popup.visible = false end
    table.sort(list, function(a, b) return tonumber(a.id:sub(2)) < tonumber(b.id:sub(2)) end)
    -- first in line = the session they gather in when no terminal is open
    local argv = { gears.filesystem.get_configuration_dir() .. "tmuxadopt", "--all", last.pane }
    for _, s in ipairs(list) do argv[#argv + 1] = s.pane end
    awful.spawn.easy_async(argv, function()
        attach(last)
        M.refresh()   -- moving tabs around may not fire any hook
    end)
end

-- Kill the given sessions, except any that got a window in the meantime.
local function kill(list)
    armed = nil
    local argv = { "tmux" }
    for _, s in ipairs(list) do
        if #argv > 1 then argv[#argv + 1] = ";" end
        for _, a in ipairs { "if-shell", "-F", "-t", s.id .. ":", "#{session_attached}", "",
                             "kill-session -t '" .. s.id .. "'" } do
            argv[#argv + 1] = a
        end
    end
    awful.spawn.easy_async(argv, M.refresh)
end

-- First click arms when something is running in there, the second one kills.
local function ask_kill(key, list)
    local busy = false
    for _, s in ipairs(list) do busy = busy or s.busy end
    if busy and armed ~= key then
        armed = key
        render()
    else
        kill(list)
    end
end

-- Forget finished commands: all of a pane's window, like looking at it does.
local function dismiss(f)
    local argv = { "tmux" }
    for _, x in ipairs(f and { f } or finished) do
        for _, opt in ipairs { "@finished", "@finished_cmd" } do
            if #argv > 1 then argv[#argv + 1] = ";" end
            for _, a in ipairs { "set-option", "-wU", "-t", x.pane, opt } do argv[#argv + 1] = a end
        end
    end
    if #argv > 1 then awful.spawn.easy_async(argv, M.refresh) end
end

-- Go to the pane: selects its tab, raises the window or opens one if detached.
local function go_to(f)
    if popup then popup.visible = false end
    dismiss(f)
    require("claude").jump_to { pid = f.pid, cwd = f.path, name = "", title = "" }
end

local function stop_rename()
    if not renaming then return end
    renaming = nil
    awful.keygrabber.stop()
end

local function rename(s, name)
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or name == s.name then return end
    awful.spawn.easy_async({ "tmux", "-u", "rename-session", "-t", s.id .. ":", "--", name }, function(_, err, _, code)
        if code ~= 0 then
            require("naughty").notification { title = "Couldn't rename the session", text = err }
        end
        M.refresh()
    end)
end

local function start_rename(s)
    stop_rename()
    armed = nil
    renaming = { id = s.id, box = wibox.widget.textbox() }
    local this = renaming
    render()
    awful.prompt.run {
        textbox       = this.box,
        text          = s.name,
        bg_cursor     = P.accent,
        exe_callback  = function(name) rename(s, name) end,
        done_callback = function()
            if renaming == this then renaming = nil end
            if popup.visible then render() end
        end,
    }
end

-- The list stays open when the pointer leaves it: a click elsewhere (window,
-- desktop, rest of the bar) or Esc (escclose.lua) closes it. Wheel doesn't count.
local function click_away(button)
    if popup and popup.visible and (button or 1) <= 3 then popup.visible = false end
end
client.connect_signal("button::press", function(_, _, _, button) click_away(button) end)
do
    local desktop = {}
    for b = 1, 3 do desktop[b] = awful.button({}, b, function() click_away(b) end) end
    awful.mouse.append_global_mousebindings(desktop)
end
local watched = setmetatable({}, { __mode = "k" })
local function watch_bars()   -- wiboxes have no class-wide button signal
    for s in screen do
        for _, bar in ipairs { s.mywibox or false, s.mytaskbar or false } do
            if bar and not watched[bar] then
                watched[bar] = true
                bar:connect_signal("button::press", function(_, x, y, button)
                    for _, f in ipairs(bar:find_widgets(x, y)) do
                        if outers[f.widget] then return end   -- our icon toggles the list itself
                    end
                    click_away(button)
                end)
            end
        end
    end
end

-- ------------------------------------------------------------------ dropdown
local function ago(t)
    local s = math.max(0, os.time() - t)
    if s < 60 then return "just now" end
    if s < 3600 then return math.floor(s / 60) .. "m ago" end
    if s < 86400 then return math.floor(s / 3600) .. "h ago" end
    return math.floor(s / 86400) .. "d ago"
end

local function span(color, text, attrs)
    return string.format('<span foreground="%s" %s>%s</span>', color, attrs or "", esc(text))
end

local function hoverable(box, color)
    box:connect_signal("mouse::enter", function() box.bg = color() end)
    box:connect_signal("mouse::leave", function() box.bg = nil end)
    return box
end

local function short(path)
    if HOME ~= "" and (path == HOME or path:sub(1, #HOME + 1) == HOME .. "/") then return "~" .. path:sub(#HOME + 1) end
    return path
end

local function duration(s)
    if s < 60 then return s .. "s" end
    if s < 3600 then return string.format("%dm %02ds", math.floor(s / 60), s % 60) end
    return string.format("%dh %02dm", math.floor(s / 3600), math.floor(s % 3600 / 60))
end

-- One finished command; used by the bubble and the list.
local function finished_row(f)
    local ok = f.code == 0
    local box = hoverable(wibox.widget {
        {
            {
                {
                    { { markup = span(ok and P.green or P.red, ok and "Finished" or "Failed (" .. f.code .. ")"),
                        widget = wibox.widget.textbox }, right = dpi(8), widget = wibox.container.margin },
                    { markup = span(P.fg, f.cmd), ellipsize = "end", widget = wibox.widget.textbox },
                    nil,
                    layout = wibox.layout.align.horizontal,
                },
                { markup = span(P.dim, "took " .. duration(f.took) .. " · " .. f.tab .. " · " .. short(f.path) ..
                      " · " .. ago(f.at), 'size="small"'), ellipsize = "end", widget = wibox.widget.textbox },
                spacing = dpi(1),
                layout  = wibox.layout.fixed.vertical,
            },
            left = dpi(10), right = dpi(10), top = dpi(6), bottom = dpi(6),
            widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(6)),
        forced_width = cfg.row_width,
        widget = wibox.container.background,
    }, function() return P.bg1 end)
    box:buttons {
        awful.button({}, 1, function() go_to(f) end),
        awful.button({}, 3, function() dismiss(f) end),
    }
    return box
end

local function row(s)
    local path = short(s.path)
    local editing = renaming and renaming.id == s.id
    local what = s.title ~= "" and s.title or s.cmd
    local named = not s.name:match("^%d+$")   -- tmux numbers the ones nobody named
    local title = named and s.name or what
    local sub = editing and span(P.dim, "Enter = save · Esc = cancel", 'size="small"')
        or armed == s.id and span(P.red, (s.busy or s.cmd) .. " is running, click ✕ again to kill", 'size="small"')
        or span(P.dim, (named and what .. " · " or "") .. path .. (s.panes > 1 and " · " .. s.panes .. " panes" or "") .. " · " .. ago(s.activity),
                'size="small"')
    local left = wibox.widget {
        {
            { image = icon("terminal", dpi(18), s.busy and P.accent or P.dim),
              forced_width = dpi(18), forced_height = dpi(18), widget = wibox.widget.imagebox },
            valign = "center", widget = wibox.container.place,
        },
        {
            editing and renaming.box or { markup = span(P.fg, title), ellipsize = "end", widget = wibox.widget.textbox },
            { markup = sub, ellipsize = "middle", widget = wibox.widget.textbox },
            layout = wibox.layout.fixed.vertical,
        },
        spacing = dpi(10),
        layout  = wibox.layout.fixed.horizontal,
    }
    if not editing then left:buttons(awful.button({}, 1, function() attach(s) end)) end
    local pen = hoverable(wibox.widget {
        {
            { image = icon("pencil", dpi(14), P.dim),
              forced_width = dpi(14), forced_height = dpi(14), widget = wibox.widget.imagebox },
            margins = dpi(6), widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(5)),
        widget = wibox.container.background,
    }, function() return P.accent .. "55" end)
    pen:buttons(awful.button({}, 1, function() start_rename(s) end))
    local x = hoverable(wibox.widget {
        {
            { image = icon("x", dpi(16), armed == s.id and P.red or P.fg),
              forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox },
            margins = dpi(5), widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(5)),
        widget = wibox.container.background,
    }, function() return P.red .. "55" end)
    x:buttons(awful.button({}, 1, function() ask_kill(s.id, { s }) end))
    return hoverable(wibox.widget {
        {
            { left, nil, { { pen, x, layout = wibox.layout.fixed.horizontal }, valign = "center", widget = wibox.container.place },
              layout = wibox.layout.align.horizontal },
            left = dpi(10), right = dpi(6), top = dpi(6), bottom = dpi(6),
            widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(6)),
        forced_width = cfg.row_width,
        widget = wibox.container.background,
    }, function() return P.bg1 end)
end

local function attach_all_row()
    local box = hoverable(wibox.widget {
        {
            { markup = span(P.fg, "Attach all"), halign = "center", widget = wibox.widget.textbox },
            margins = dpi(6), widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(6)),
        forced_width = cfg.row_width,
        widget = wibox.container.background,
    }, function() return P.accent .. "55" end)
    box:buttons(awful.button({}, 1, attach_all))
    return box
end

local function kill_all_row()
    local box = hoverable(wibox.widget {
        {
            { markup = armed == "all" and span(P.red, "Programs are running, click again to kill all")
                  or span(P.fg, "Kill all"),
              halign = "center", widget = wibox.widget.textbox },
            margins = dpi(6), widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(6)),
        forced_width = cfg.row_width,
        widget = wibox.container.background,
    }, function() return P.red .. "55" end)
    box:buttons(awful.button({}, 1, function() ask_kill("all", sessions) end))
    return box
end

render = function()
    local rows = { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    local function heading(text) rows[#rows + 1] = { markup = span(P.dim, text), widget = wibox.widget.textbox } end
    if #finished > 0 then heading("Finished commands") end
    for i = 1, math.min(#finished, 8) do rows[#rows + 1] = finished_row(finished[i]) end
    if #sessions > 0 then heading("Detached tmux sessions") end
    for _, s in ipairs(sessions) do rows[#rows + 1] = row(s) end
    if #sessions > 1 then
        rows[#rows + 1] = attach_all_row()
        rows[#rows + 1] = kill_all_row()
    end
    popup.widget = wibox.widget { rows, margins = dpi(8), widget = wibox.container.margin }
end

function M.is_open() return popup ~= nil and popup.visible == true end
do  -- tooltips stay hidden while any bar dropdown is open (barwidgets wrapper)
    local prev = _G.somewm_dropdown_open
    _G.somewm_dropdown_open = function() return M.is_open() or (prev and prev() or false) end
end

local anchor_x   -- set while opening by key: centre on the bar icon, not the pointer
function M.dropdown()
    if not popup then
        popup = awful.popup {
            widget       = wibox.widget.textbox(),
            ontop        = true,
            visible      = false,
            bg           = beautiful.bg_normal,
            border_width = dpi(2),
            border_color = P.accent,
            shape        = ui.rounded(dpi(8)),
        }
        popup:connect_signal("property::visible", function()
            if not popup.visible then stop_rename() end
        end)
        ui.on_accent(function(col) popup.border_color = col end)
        ui.track(popup, "tmux")
    end
    if popup.visible then popup.visible = false; return end
    if #sessions + #finished == 0 then return end
    armed = nil
    watch_bars()
    bubble_update(nil)
    M.refresh()   -- what runs in them changes without any hook
    render()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = cfg.row_width + 2 * dpi(8) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min((anchor_x or mc.x) - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    popup.visible = true
end

-- ------------------------------------------------------------------ bubble
local bubble = { keys = {} }   -- keys: finished commands it shows, until clicked, seen or Esc
local ARROW = dpi(8)

-- Where the icon is on screen s: find_widgets scans the bar.
local function widget_geometry(s)
    local bar = s.mywibox
    if not bar then return end
    for x = 0, bar.width - 1, 4 do
        for _, f in ipairs(bar:find_widgets(x, math.floor(bar.height / 2))) do
            if outers[f.widget] then return { x = bar.x + f.x, y = bar.y, width = f.width, height = bar.height } end
        end
    end
end

local function bubble_render()
    local list = wibox.widget { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    local n = 0
    for _, f in ipairs(finished) do   -- newest first, max 4
        if bubble.keys[f.key] and n < 4 then
            n = n + 1
            list:add(finished_row(f))
        end
    end
    local s = awful.screen.focused()
    local geo = n > 0 and widget_geometry(s)
    if not geo then
        if bubble.popup then bubble.popup.visible = false end
        return
    end
    if not bubble.popup then
        bubble.popup = awful.popup { widget = wibox.widget.textbox(), ontop = true, visible = false,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = P.accent,
            -- (somewm draws an infobubble border white whatever its colour)
            shape = function(cr, w, h)
                gears.shape.infobubble(cr, w, h, dpi(8), ARROW, bubble.arrow_at or dpi(10))
            end }
        require("escclose").register(bubble.popup, function()   -- Esc: only the list keeps them
            bubble.keys = {}
            bubble.popup.visible = false
        end)
        ui.on_accent(function(col) bubble.popup.border_color = col end)
    end
    local p = bubble.popup
    p.widget = wibox.widget { list, left = dpi(4), right = dpi(4), bottom = dpi(4), top = ARROW + dpi(4),
        widget = wibox.container.margin }
    local width, bw = cfg.row_width + 2 * dpi(4), dpi(2)
    local cx = geo.x + math.floor(geo.width / 2)
    local x = math.max(s.geometry.x + dpi(4), math.min(cx - math.floor(width / 2) - bw,
        s.geometry.x + s.geometry.width - width - 2 * bw - dpi(4)))
    local arrow_at = math.max(dpi(10), math.min(cx - x - bw - ARROW, width - dpi(10) - 2 * ARROW))
    bubble.arrow_at = arrow_at
    p.screen = s
    p.x, p.y = x, geo.y + geo.height + dpi(2)
    p.visible = true
end

-- fresh: keys that just finished; nil hides the bubble (the list is open)
bubble_update = function(fresh)
    if not fresh or M.is_open() then
        bubble.keys = {}
    elseif not require("naughty").suspended then   -- Do Not Disturb: icon and list only
        for k in pairs(fresh) do bubble.keys[k] = true end
    end
    -- the icon may have appeared just now: let the bar lay it out first
    if next(bubble.keys) then
        gears.timer.start_new(0.15, function() bubble_render() return false end)
    elseif bubble.popup and bubble.popup.visible then
        bubble_render()
    end
end

awesome.connect_signal("exit", function()
    if bubble.popup then bubble.popup.visible = false end
end)

-- ------------------------------------------------------------------ widget
-- Win+I: open under the bar icon with the pointer on it, ready to click.
function M.toggle_by_key()
    if not M.is_open() and #sessions + #finished == 0 then
        require("naughty").notification { title = "tmux", text = "No detached sessions", timeout = 2 }
        return
    end
    local g = widget_geometry(awful.screen.focused())
    anchor_x = g and math.floor(g.x + g.width / 2)
    local ok, err = pcall(M.dropdown)
    anchor_x = nil
    if not ok then error(err) end
    if not M.is_open() then return end
    require("gears").timer.delayed_call(function()   -- its size is known after the layout
        if M.is_open() then
            mouse.coords({ x = popup.x + math.floor(popup.width / 2), y = popup.y + math.floor(popup.height / 2) }, true)
        end
    end)
end

function M.widget(wrap)
    local count = wibox.widget { text = tostring(#sessions), widget = wibox.widget.textbox }
    local img = wibox.widget { image = icon("terminal", dpi(16), icon_color()),
        forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox }
    parts[count] = img
    local w = wibox.widget {
        {
            img, valign = "center", widget = wibox.container.place,
        },
        count,
        spacing = dpi(4),
        layout  = wibox.layout.fixed.horizontal,
    }
    w:buttons(awful.button({}, 1, M.dropdown))
    awful.tooltip {
        objects = { w },
        timer_function = function()
            local t = {}
            if #finished > 0 then t[1] = #finished .. (#finished == 1 and " finished command" or " finished commands") end
            if #sessions > 0 then
                t[#t + 1] = #sessions .. (#sessions == 1 and " detached tmux session" or " detached tmux sessions")
            end
            return table.concat(t, "\n")
        end,
    }
    local outer = wrap and wrap(w) or w
    outer.visible = #sessions + #finished > 0
    outers[outer] = true
    outer._count = count   -- keep the weakly held textbox alive with the widget
    return outer
end

M._sessions = function() return sessions, armed end   -- test hooks
M._finished = function() return finished, bubble end
M._go_to, M._dismiss = go_to, dismiss
M._attach_all = attach_all
M._attach, M._ask_kill, M._parse, M._start_rename = attach, ask_kill, parse, start_rename

gears.timer { timeout = cfg.poll, autostart = true, callback = M.refresh }
M.refresh()

return M
