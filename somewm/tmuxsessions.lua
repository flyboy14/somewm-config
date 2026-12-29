-- tmuxsessions.lua: tmux sessions left running after their window was closed.
--   * hidden while every session has a window
--   * icon + count otherwise; click → list: row click reopens the session in a
--     terminal, ✎ renames it, ✕ kills it, "Kill all" kills every one listed. If something
--     other than a shell is running, killing takes a second click.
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
local counts = setmetatable({}, { __mode = "k" })
local popup, render
local renaming          -- { id, box } while a name is being edited

-- ------------------------------------------------------------------ data
local SEP = "|:|"
local FORMAT = table.concat({ "#{session_id}", "#{session_attached}", "#{session_name}", "#{session_activity}",
    "#{&&:#{window_active},#{pane_active}}", "#{pane_current_command}", "#{pane_current_path}",
    "#{host}", "#{pane_title}" }, SEP)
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
    local by, list = {}, {}
    for line in out:gmatch("[^\n]+") do
        local f = split(line)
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
                s.title = f[9] ~= f[8] and f[9] or ""
            end
        end
    end
    table.sort(list, function(a, b)
        if a.activity ~= b.activity then return a.activity > b.activity end
        return a.id < b.id
    end)
    return list
end

local function update()
    for o in pairs(outers) do o.visible = #sessions > 0 end
    for t in pairs(counts) do t.text = tostring(#sessions) end
    if popup and popup.visible then
        if #sessions == 0 then popup.visible = false
        elseif not renaming then render() end   -- a redraw would drop the text being typed
    end
end

function M.refresh()
    -- -u: UTF-8 titles whatever locale the compositor was started with
    awful.spawn.easy_async({ "tmux", "-u", "list-panes", "-a", "-F", FORMAT }, function(out, _, _, code)
        sessions = code == 0 and parse(out) or {}   -- no server: no sessions
        update()
    end)
end

-- ------------------------------------------------------------------ actions
local function attach(s)
    if popup then popup.visible = false end
    -- your own launch: let the new window past the focus guard
    pcall(function() require("workspaces").note_launch("foot") end)
    awful.spawn({ "foot", "tmux", "attach-session", "-t", s.id })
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

-- clicking a window ends the edit, otherwise typing would still land in it
client.connect_signal("button::press", function()
    if renaming then popup.visible = false end
end)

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

local function row(s)
    local path = s.path
    if HOME ~= "" and (path == HOME or path:sub(1, #HOME + 1) == HOME .. "/") then path = "~" .. path:sub(#HOME + 1) end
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
    local rows = { spacing = dpi(2), layout = wibox.layout.fixed.vertical,
        { markup = span(P.dim, "Detached tmux sessions"), widget = wibox.widget.textbox } }
    for _, s in ipairs(sessions) do rows[#rows + 1] = row(s) end
    if #sessions > 1 then rows[#rows + 1] = kill_all_row() end
    popup.widget = wibox.widget { rows, margins = dpi(8), widget = wibox.container.margin }
end

function M.is_open() return popup ~= nil and popup.visible == true end
do  -- tooltips stay hidden while any bar dropdown is open (barwidgets wrapper)
    local prev = _G.somewm_dropdown_open
    _G.somewm_dropdown_open = function() return M.is_open() or (prev and prev() or false) end
end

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
        popup:connect_signal("mouse::leave", function()
            if not renaming then popup.visible = false end
        end)
        popup:connect_signal("property::visible", function()
            if not popup.visible then stop_rename() end
        end)
        ui.on_accent(function(col) popup.border_color = col end)
        ui.track(popup, "tmux")
    end
    if popup.visible then popup.visible = false; return end
    if #sessions == 0 then return end
    armed = nil
    M.refresh()   -- what runs in them changes without any hook
    render()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = cfg.row_width + 2 * dpi(8) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min(mc.x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    popup.visible = true
end

-- ------------------------------------------------------------------ widget
function M.widget(wrap)
    local count = wibox.widget { text = tostring(#sessions), widget = wibox.widget.textbox }
    counts[count] = true
    local w = wibox.widget {
        {
            { image = icon("terminal", dpi(16), P.fg),
              forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox },
            valign = "center", widget = wibox.container.place,
        },
        count,
        spacing = dpi(4),
        layout  = wibox.layout.fixed.horizontal,
    }
    w:buttons(awful.button({}, 1, M.dropdown))
    awful.tooltip {
        objects = { w },
        timer_function = function()
            return #sessions == 1 and "1 detached tmux session" or #sessions .. " detached tmux sessions"
        end,
    }
    local outer = wrap and wrap(w) or w
    outer.visible = #sessions > 0
    outers[outer] = true
    outer._count = count   -- keep the weakly held textbox alive with the widget
    return outer
end

M._sessions = function() return sessions, armed end   -- test hooks
M._attach, M._ask_kill, M._parse, M._start_rename = attach, ask_kill, parse, start_rename

gears.timer { timeout = cfg.poll, autostart = true, callback = M.refresh }
M.refresh()

return M
