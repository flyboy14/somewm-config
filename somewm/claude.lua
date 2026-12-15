-- claude.lua: Claude assistant in the bar.
--
--   spark icon          grey = no sessions / all idle, spinning orange = a
--                       session is working, blinking red = one waits for you
--   badge               red count = sessions waiting; else "<terminal>|<vscode>"
--   tokens              today's tokens (input + output + cache writes; cache
--                       reads in the tooltip), from the transcripts, every 60 s
--
--   icon  left / Mod4+a  quick-ask popup (claude -p, streamed answer,
--                        follow-ups continue the same conversation)
--   badge left           jump to the waiting session (none waiting: panel)
--   middle click         new interactive `claude` in a terminal
--   right click          live sessions panel → click a row to jump, ✎ to rename
--   scroll               cycle through sessions (jumps to each)
--
--   Alerts: a bubble under the widget says "Needs you" when a session starts
--   waiting, "Finished" when one that worked >= notify_min_busy s goes idle
--   (skipped when its window is focused, or in DND). Click an entry to jump,
--   right click to dismiss; hovering keeps it open.
--
--   Quick-ask keys: Enter send · Esc stop (while streaming) / close ·
--   PgUp/PgDn scroll · Ctrl+1..9 copy code block n of the last answer.
--
--   local claude = require("claude")
--   claude.setup { terminal = "tilix", cwd = os.getenv("HOME") .. "/claude" }
--   claude.widget(), claude.toggle()

local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local dpi       = beautiful.xresources.apply_dpi
local lgi       = require("lgi")
local cairo     = lgi.cairo

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    accent = P.accent, -- popup/panel borders, prompt (follows live accent)
    brand = P.brand,   -- warm orange spark
    idle  = P.dim,
    busy  = P.accent,
    wait  = P.red,
    fg    = P.fg,
    bg1   = P.bg1,
    code  = P.lime,
    bright = P.yellow,
}

local HOME = os.getenv("HOME")
local cfg = {
    terminal = "tilix",
    cwd      = HOME .. "/claude",     -- interactive sessions start here
    ask_cwd  = HOME,                  -- quick-ask runs here
    model    = "haiku",               -- quick-ask default (nil = Claude Code default)
    models   = { "default", "fable", "opus", "sonnet" },   -- quick-ask model pills ("default" = cfg.model)
    tools    = "",                    -- quick-ask: no tools (fast, no prompts)
    ro_tools = "Read,Grep,Glob,WebSearch,WebFetch",            -- "Tools: on"
    width    = dpi(600),
    panel_width = dpi(440),
    max_clip = 20000,                 -- chars of clipboard sent as context
    notify   = true,
    notify_min_busy = 20,             -- "finished" only after this many seconds busy
    usage_bar = "fresh",              -- bar tokens: "fresh" (no cache reads) | "total" | false
    usage_interval = 60,              -- seconds between transcript scans
    usage_font = "monospace 11",      -- token/$ details in the click panel (tooltip stays theme font)
}

function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
end

local esc = gears.string.xml_escape

---------------------------------------------------------------------------
-- Spark icon frames, drawn with cairo (crisp at any size, any colour).
-- Same geometry as icons/claude-spark.svg: 4 lines through the centre.
-- The spark is 8-fold symmetric, so 0..45° of rotation loops seamlessly.
---------------------------------------------------------------------------
local FRAME_PX, SPIN_FRAMES = 64, 8
local function spark(color, angle, alpha)
    local img = cairo.ImageSurface.create(cairo.Format.ARGB32, FRAME_PX, FRAME_PX)
    local cr = cairo.Context.create(img)
    local r, g, b = gears.color.parse_color(color)
    cr:set_source_rgba(r, g, b, alpha or 1)
    cr:set_line_width(FRAME_PX * 2.6 / 24)
    cr:set_line_cap(cairo.LineCap.ROUND)
    cr:translate(FRAME_PX / 2, FRAME_PX / 2)
    cr:rotate(angle or 0)
    local L = FRAME_PX * 9.5 / 24
    for i = 0, 3 do
        local a = i * math.pi / 4
        cr:move_to(-L * math.cos(a), -L * math.sin(a))
        cr:line_to(L * math.cos(a), L * math.sin(a))
    end
    cr:stroke()
    img:flush()
    return img
end

local SPARK = {}
local function build_frames()
    SPARK.idle  = spark(C.idle)
    SPARK.brand = spark(C.brand)
    SPARK.wait  = spark(C.wait)
    SPARK.wait_dim = spark(C.wait, 0, 0.3)
    SPARK.spin = {}
    for i = 0, SPIN_FRAMES - 1 do
        SPARK.spin[i + 1] = spark(C.busy, i * (math.pi / 4) / SPIN_FRAMES)
    end
end
require("ui").bind(C, "busy")
require("ui").bind(C, "accent")
build_frames()

---------------------------------------------------------------------------
-- Session tracking (~/.claude/sessions/<pid>.json, written by Claude Code)
---------------------------------------------------------------------------
local SESS_DIR = HOME .. "/.claude/sessions"
local sessions = {}          -- terminal sessions: { pid, name, status, cwd, waiting, ... }
local vscode_sessions = {}
local widgets = setmetatable({}, { __mode = "k" })   -- weak: widgets of removed screens get collected

local read_file = require("ui").read_file

---------------------------------------------------------------------------
-- Token usage (claude-usage.sh scans today's transcripts)
---------------------------------------------------------------------------
local USAGE_SH = gears.filesystem.get_configuration_dir() .. "claude-usage.sh"
local usage = nil   -- { today = {in,out,cw,cr}, h5 = {...}, models = { {name, counts} }, sess = { sid = counts } }
local usage_running, usage_last = false, 0
local render_usage   -- set below render_widgets

local function fmt_tokens(n)
    n = n or 0
    if n >= 1e9 then return string.format("%.1fB", n / 1e9) end
    if n >= 1e6 then return string.format("%.1fM", n / 1e6) end
    if n >= 1e3 then return string.format("%.0fk", n / 1e3) end
    return tostring(math.floor(n))
end
local function fresh(c) return c and (c[1] + c[2] + c[3]) or 0 end
local function total(c) return c and (c[1] + c[2] + c[3] + c[4]) or 0 end
local function usd(c)
    local v = c and c[5] or 0
    if v >= 100 then return string.format("$%.0f", v) end
    if v >= 1 then return string.format("$%.1f", v) end
    return string.format("$%.2f", v)
end

local function refresh_usage()
    if usage_running then return end
    usage_running, usage_last = true, os.time()
    awful.spawn.easy_async({ "sh", USAGE_SH }, function(out)
        usage_running = false
        local u = { models = {}, sess = {} }
        for line in out:gmatch("[^\n]+") do
            local f = {}
            for x in line:gmatch("[^\t]+") do f[#f + 1] = x end
            local function counts(i)
                return { tonumber(f[i]) or 0, tonumber(f[i + 1]) or 0, tonumber(f[i + 2]) or 0, tonumber(f[i + 3]) or 0,
                         tonumber(f[i + 4]) or 0 }   -- [5] = rough USD at API prices
            end
            if f[1] == "T" then u.today = counts(2)
            elseif f[1] == "H" then u.h5 = counts(2)
            elseif f[1] == "M" then u.models[#u.models + 1] = { name = f[2], c = counts(3) }
            elseif f[1] == "S" then u.sess[f[2]] = counts(3) end
        end
        if not u.today then return end   -- script failed: keep the old numbers
        table.sort(u.models, function(a, b) return total(a.c) > total(b.c) end)
        usage = u
        if render_usage then render_usage() end
    end)
end
M.refresh_usage = refresh_usage
M._usage = function() return usage end

local function usage_lines()
    if not usage then return { "Tokens: counting…" } end
    local t, h = usage.today, usage.h5
    local l = {
        string.format("Today    %6s  +%s cached  ≈ %s", fmt_tokens(fresh(t)), fmt_tokens(t[4]), usd(t)),
        string.format("  in %s · out %s · write %s", fmt_tokens(t[1]), fmt_tokens(t[2]), fmt_tokens(t[3])),
        string.format("5 hours  %6s  +%s cached  ≈ %s", fmt_tokens(fresh(h)), fmt_tokens(h[4]), usd(h)),
    }
    for _, m in ipairs(usage.models) do
        l[#l + 1] = string.format("  %-10s %6s  ≈ %s", (m.name:gsub("^claude%-", "")), fmt_tokens(fresh(m.c)), usd(m.c))
    end
    return l
end

local function json_str(s, key)
    local v = s:match('"' .. key .. '":"(.-[^\\])"') or s:match('"' .. key .. '":""')
    if not v then return nil end
    return (v:gsub('\\"', '"'):gsub("\\n", " "):gsub("\\\\", "\\"))
end

-- What a waiting session waits for: waitingFor is a string or an object
local function wait_detail(s)
    local str = s:match('"waitingFor":"([^"]+)"')
    if str then return str end
    local obj = s:match('"waitingFor":(%b{})')
    if not obj then return nil end
    return json_str(obj, "message") or json_str(obj, "title") or json_str(obj, "toolName")
        or json_str(obj, "tool") or json_str(obj, "type") or "input"
end

-- Renaming. The new title goes into the transcript as a "custom-title" line,
-- which is how the VS Code extension renames: the running session adopts it on
-- its next prompt, and /resume lists it. Until then the name is kept here
-- (sid -> { at = ms, name }), also across reloads.
local NAMES_FILE = HOME .. "/.cache/somewm/claude-names"
local names = {}
for sid, at, name in (read_file(NAMES_FILE) or ""):gmatch("([%x%-]+)\t(%d+)\t([^\n]+)") do
    names[sid] = { at = tonumber(at), name = name }
end

local function save_names()
    local f = io.open(NAMES_FILE, "w")
    if not f then return end
    for sid, n in pairs(names) do f:write(string.format("%s\t%.0f\t%s\n", sid, n.at, n.name)) end
    f:close()
end

local function rename_session(sess, name)
    name = name:gsub("%c", " "):match("^%s*(.-)%s*$")
    if name == "" or name == sess.name or not sess.sid then return end
    names[sess.sid] = { at = os.time() * 1000, name = name }
    save_names()
    local line = string.format('{"type":"custom-title","sessionId":"%s","customTitle":"%s"}',
        sess.sid, (name:gsub('[\\"]', "\\%0")))
    -- only an existing transcript: there is none before the first prompt
    local root = HOME .. "/.claude/projects"
    local ok, enum = pcall(function()
        return lgi.Gio.File.new_for_path(root):enumerate_children("standard::name", 0)
    end)
    if not ok or not enum then return end
    for info in function() return enum:next_file() end do
        local path = string.format("%s/%s/%s.jsonl", root, info:get_name(), sess.sid)
        if gears.filesystem.file_readable(path) then
            local f = io.open(path, "a")
            if f then f:write(line, "\n"); f:close() end
        end
    end
    enum:close()
end

local function scan_sessions()
    local list = {}
    local ok, enum = pcall(function()
        return lgi.Gio.File.new_for_path(SESS_DIR):enumerate_children("standard::name", 0)
    end)
    if not ok or not enum then return list end
    for info in function() return enum:next_file() end do
        local f = info:get_name()
        local pid = f:match("^(%d+)%.json$")
        if pid and gears.filesystem.dir_readable("/proc/" .. pid) then
            local s = read_file(SESS_DIR .. "/" .. f) or ""
            -- terminal (entrypoint "cli") and VS Code extension ("claude-vscode")
            local entry = json_str(s, "entrypoint")
            if json_str(s, "kind") == "interactive" then
                local detail = wait_detail(s)
                local title = json_str(s, "name") or ("session " .. pid)
                local sid = json_str(s, "sessionId")
                local own = sid and names[sid]
                -- renamed inside Claude Code since: that name wins
                if own and json_str(s, "nameSource") == "user"
                    and (tonumber(s:match('"nameSince":(%d+)')) or 0) > own.at then
                    names[sid], own = nil, nil
                    save_names()
                end
                list[#list + 1] = {
                    pid     = tonumber(pid),
                    name    = own and own.name or title,
                    title   = title,   -- what Claude Code itself calls it (window title)
                    status  = json_str(s, "status") or "?",
                    cwd     = json_str(s, "cwd") or "",
                    waiting = detail ~= nil,
                    detail  = detail,
                    since   = tonumber(s:match('"statusUpdatedAt":(%d+)')),
                    sid     = sid,
                    vscode  = entry ~= nil and entry:find("vscode", 1, true) ~= nil,
                }
            end
        end
    end
    enum:close()
    table.sort(list, function(a, b) return a.pid < b.pid end)
    return list
end

local function session_state(sess)
    if sess.waiting or (sess.status ~= "busy" and sess.status ~= "idle") then return "wait" end
    return sess.status == "busy" and "busy" or "idle"
end

-- waiting first, then working, then idle
local STATE_ORDER = { wait = 1, busy = 2, idle = 3 }
local function by_state(list)
    local l = gears.table.clone(list, false)
    table.sort(l, function(a, b)
        local oa, ob = STATE_ORDER[session_state(a)], STATE_ORDER[session_state(b)]
        if oa ~= ob then return oa < ob end
        return a.pid < b.pid
    end)
    return l
end

local function all_sessions()
    local all = {}
    for _, s in ipairs(sessions) do all[#all + 1] = s end
    for _, s in ipairs(vscode_sessions) do all[#all + 1] = s end
    return all
end

-- busy/waiting across terminal AND VS Code sessions (a VS Code session
-- waiting on a permission prompt needs you just as much)
local function summary()
    local busy, wait = 0, 0
    for _, s in ipairs(all_sessions()) do
        local st = session_state(s)
        if st == "busy" then busy = busy + 1 elseif st == "wait" then wait = wait + 1 end
    end
    return busy, wait
end

local function duration(ms)
    if not ms then return "" end
    local s = math.max(0, os.time() - math.floor(ms / 1000))
    if s < 60 then return s .. "s" end
    if s < 3600 then return math.floor(s / 60) .. "m" end
    if s < 86400 then return string.format("%dh%02dm", math.floor(s / 3600), math.floor(s % 3600 / 60)) end
    return math.floor(s / 86400) .. "d"
end

local function short_path(p)
    if p:sub(1, #HOME) == HOME then p = "~" .. p:sub(#HOME + 1) end
    return p
end

---------------------------------------------------------------------------
-- Jumping to a session's window
---------------------------------------------------------------------------
-- VS Code session → its Code window: titles end in "<folder> - Code - OSS"
-- (or "- Visual Studio Code"), so match the session cwd's folder name.
local function vscode_client(sess)
    local folder = sess.cwd:match("([^/]+)/*$") or ""
    local best
    for _, c in ipairs(client.get()) do
        local cls = (c.class or ""):lower()
        if cls:find("code", 1, true) then
            best = best or c
            if folder ~= "" and c.name and c.name:find(folder, 1, true) then return c end
        end
    end
    return best
end

-- Find the terminal window of a session: Claude Code puts the session name
-- in the terminal title; fall back to walking the process tree to a client pid.
local function client_for_session(sess)
    if sess.vscode then return vscode_client(sess) end
    for _, c in ipairs(client.get()) do
        if c.name and sess.title ~= "" and c.name:find(sess.title, 1, true) then return c end
    end
    local by_pid = {}
    for _, c in ipairs(client.get()) do if c.pid then by_pid[c.pid] = c end end
    local pid = sess.pid
    for _ = 1, 12 do
        if by_pid[pid] then return by_pid[pid] end
        local st = read_file("/proc/" .. pid .. "/stat")
        local ppid = st and tonumber(st:match("^%d+ %b() %S (%d+)"))
        if not ppid or ppid <= 1 then break end
        pid = ppid
    end
end

-- Terminal tab of a session: walk up the process tree for TILIX_ID (each
-- tilix terminal exports its UUID), so all sessions sharing one tilix window
-- can still be told apart.
local function tilix_id(pid)
    for _ = 1, 6 do
        local env = read_file("/proc/" .. pid .. "/environ")
        local id = env and env:match("%zTILIX_ID=([%x%-]+)") or (env and env:match("^TILIX_ID=([%x%-]+)"))
        if id then return id end
        local st = read_file("/proc/" .. pid .. "/stat")
        local ppid = st and tonumber(st:match("^%d+ %b() %S (%d+)"))
        if not ppid or ppid <= 1 then return end
        pid = ppid
    end
end

local function raise(c)
    if not c then return end
    if c.first_tag and not c.first_tag.selected then c.first_tag:view_only() end
    c.minimized = false
    c:activate { context = "claude_session", raise = true }
end

local function jump_to(sess)
    if not sess.vscode then
        local tid = tilix_id(sess.pid)
        if tid then
            awful.spawn({ "gdbus", "call", "--session", "-d", "com.gexperts.Tilix",
                "-o", "/com/gexperts/Tilix", "-m", "org.gtk.Actions.Activate",
                "activate-terminal", "[<'" .. tid .. "'>]", "{}" })
        end
    end
    raise(client_for_session(sess))
end

local function spawn_terminal(cmd)
    awful.spawn({ cfg.terminal, "--working-directory=" .. cfg.cwd, "-e", cmd })
end

---------------------------------------------------------------------------
-- Bar icon animation: spin while busy, blink while waiting. The timer only
-- runs while there is something to animate.
---------------------------------------------------------------------------
local anim = { mode = "idle", frame = 0, timer = nil }

local function anim_image()
    if anim.mode == "busy" then return SPARK.spin[anim.frame % SPIN_FRAMES + 1] end
    if anim.mode == "wait" then return (anim.frame % 2 == 0) and SPARK.wait or SPARK.wait_dim end
    return SPARK.idle
end

local function paint_icons()
    local img = anim_image()
    for w in pairs(widgets) do w.icon.image = img end
end

local function set_anim(mode)
    if mode == anim.mode then return end
    anim.mode, anim.frame = mode, 0
    if anim.timer then anim.timer:stop(); anim.timer = nil end
    if mode ~= "idle" then
        anim.timer = gears.timer {
            timeout   = mode == "busy" and 0.1 or 0.6,   -- busy spin 10 fps (5 looked choppy)
            autostart = true,
            callback  = function() anim.frame = anim.frame + 1; paint_icons() end,
        }
    end
    paint_icons()
end

local function render_widgets()
    local busy, wait = summary()
    set_anim(wait > 0 and "wait" or (busy > 0 and "busy" or "idle"))
    for w in pairs(widgets) do
        if wait > 0 then
            w.badge:set_markup(string.format('<span foreground="%s"><b>%d</b></span>', C.wait, wait))
        elseif #sessions + #vscode_sessions > 0 then
            -- terminal / VS Code session counts, e.g. "4|3"
            w.badge:set_markup(string.format('<span foreground="%s">%d|%d</span>',
                C.idle, #sessions, #vscode_sessions))
        else
            w.badge:set_markup("")
        end
    end
    if render_usage then render_usage() end
end

render_usage = function()
    local text = ""
    if usage and cfg.usage_bar then
        local n = cfg.usage_bar == "total" and total(usage.today) or fresh(usage.today)
        if n > 0 then
            text = string.format('<span foreground="%s">(%s)</span>', C.idle, fmt_tokens(n))   -- $ lives in tooltip/panel
        end
    end
    for w in pairs(widgets) do
        if w.tokens then
            w.tokens:set_markup(text)
            w.tokens.visible = text ~= ""
        end
    end
end

---------------------------------------------------------------------------
-- Notifications on state changes
---------------------------------------------------------------------------
local prev = nil   -- pid -> { state, busy_since }; nil until the first scan

-- Alerts appear as a tooltip-style bubble hanging under the bar widget
-- (not as notifications). Click an entry to jump, right click to dismiss.
-- Respects DND (naughty.suspended): the blinking icon/badge still shows it.
local bubble = { items = {}, popup = nil, ticker = nil, hover = false }
local BUBBLE_W, ARROW = dpi(320), dpi(8)

-- Where is our widget on screen s? find_widgets scans the bar (x cached).
local widget_x = {}
local function widget_geometry(s)
    local bar = s.mywibox
    if not bar then return end
    local function hit(x)
        for _, f in ipairs(bar:find_widgets(x, math.floor(bar.height / 2))) do
            if widgets[f.widget] then return f end
        end
    end
    local f = widget_x[s] and hit(widget_x[s])
    if not f then
        for x = bar.width - 1, 0, -4 do
            f = hit(x)
            if f then break end
        end
    end
    if not f then return end
    widget_x[s] = f.x + math.floor(f.width / 2)
    return { x = bar.x + f.x, y = bar.y, width = f.width, height = bar.height }
end

local bubble_render   -- forward decl

local function bubble_hide()
    if bubble.popup then bubble.popup.visible = false end
    if bubble.ticker then bubble.ticker:stop(); bubble.ticker = nil end
end

local function bubble_drop(pid, kind)
    local keep = {}
    for _, it in ipairs(bubble.items) do
        if not (it.sess.pid == pid and (kind == nil or it.kind == kind)) then keep[#keep + 1] = it end
    end
    if #keep ~= #bubble.items then
        bubble.items = keep
        bubble_render()
    end
end

local function bubble_row(it)
    local wait = it.kind == "wait"
    local col = wait and C.wait or C.busy
    local where = short_path(it.sess.cwd) .. (it.sess.vscode and " · VS Code" or "")
    local sub = (wait and it.sess.detail) and (it.sess.detail .. " · " .. where) or where
    local row = wibox.widget {
        {
            {
                {
                    markup = string.format('<span foreground="%s">%s</span>', col,
                        wait and "Needs you" or "Finished"),
                    widget = wibox.widget.textbox,
                },
                right = dpi(8), widget = wibox.container.margin,
            },
            {
                markup = string.format('<span foreground="%s">%s</span>', C.fg, esc(it.sess.name)),
                ellipsize = "end", widget = wibox.widget.textbox,
            },
            nil,
            layout = wibox.layout.align.horizontal,
        },
        {
            markup = string.format('<span foreground="%s" size="small">%s</span>', C.idle, esc(sub)),
            ellipsize = "end", widget = wibox.widget.textbox,
        },
        spacing = dpi(1),
        layout  = wibox.layout.fixed.vertical,
    }
    local bg = wibox.widget {
        { row, left = dpi(8), right = dpi(8), top = dpi(4), bottom = dpi(4), widget = wibox.container.margin },
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(5)) end,
        widget = wibox.container.background,
    }
    bg:connect_signal("mouse::enter", function() bg.bg = C.bg1 end)
    bg:connect_signal("mouse::leave", function() bg.bg = nil end)
    bg:buttons {
        awful.button({}, 1, function() bubble_drop(it.sess.pid); jump_to(it.sess) end),
        awful.button({}, 3, function() bubble_drop(it.sess.pid, it.kind) end),
    }
    return bg
end

bubble_render = function()
    if #bubble.items == 0 then return bubble_hide() end
    local s = awful.screen.focused()
    local geo = widget_geometry(s)
    if not geo then
        for other in screen do
            geo = widget_geometry(other)
            if geo then s = other break end
        end
    end
    if not geo then return end
    if not bubble.popup then
        bubble.popup = awful.popup {
            widget        = wibox.widget.textbox(),
            ontop         = true,
            visible       = false,
            minimum_width = BUBBLE_W,
            maximum_width = BUBBLE_W,
            bg            = beautiful.bg_normal,
            border_width  = dpi(2),
            border_color  = C.brand,
        }
        bubble.popup._esc_ignore = true   -- passive alerts: no Esc grab (escclose.lua)
        bubble.popup:connect_signal("mouse::enter", function() bubble.hover = true end)
        bubble.popup:connect_signal("mouse::leave", function() bubble.hover = false end)
    end
    local p = bubble.popup
    local list = wibox.widget { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    for i = #bubble.items, math.max(1, #bubble.items - 3), -1 do   -- newest first, max 4
        list:add(bubble_row(bubble.items[i]))
    end
    p.widget = wibox.widget {
        list,
        left = dpi(4), right = dpi(4), bottom = dpi(4), top = ARROW + dpi(4),
        widget = wibox.container.margin,
    }
    local wa = s.geometry
    local bw = p.border_width or 0
    local cx = geo.x + math.floor(geo.width / 2)
    local x = math.max(wa.x + dpi(4), math.min(cx - math.floor(BUBBLE_W / 2) - bw,
        wa.x + wa.width - BUBBLE_W - 2 * bw - dpi(4)))
    local arrow_at = math.max(dpi(10), math.min(cx - x - bw - ARROW, BUBBLE_W - dpi(10) - 2 * ARROW))
    p.shape = function(cr, w, h) gears.shape.infobubble(cr, w, h, dpi(8), ARROW, arrow_at) end
    p.border_color = C.brand
    p.screen = s
    p.x, p.y = x, geo.y + geo.height + dpi(2)
    p.visible = true
    if not bubble.ticker then
        bubble.ticker = gears.timer {
            timeout = 1,
            callback = function()
                if bubble.hover then return end   -- reading it: don't expire
                local now, keep = os.time(), {}
                for _, it in ipairs(bubble.items) do
                    if it.expires > now then keep[#keep + 1] = it end
                end
                if #keep ~= #bubble.items then bubble.items = keep; bubble_render() end
                -- nothing left to expire: sleep until the next bubble
                if #bubble.items == 0 then bubble.ticker:stop() end
            end,
        }
    end
    if not bubble.ticker.started then bubble.ticker:start() end
end

local function notify(sess, kind)
    if not cfg.notify or naughty.suspended then return end
    local c = client_for_session(sess)
    if c and client.focus == c and (sess.vscode or c.name and c.name:find(sess.name, 1, true)) then
        return   -- you're already looking at it
    end
    -- one entry per session: the newest event replaces an older one
    local keep = {}
    for _, it in ipairs(bubble.items) do
        if it.sess.pid ~= sess.pid then keep[#keep + 1] = it end
    end
    keep[#keep + 1] = { sess = sess, kind = kind,
        expires = os.time() + (kind == "wait" and 60 or 10) }
    bubble.items = keep
    bubble_render()
end

local function detect_changes(all)
    local now = os.time()
    local next_prev = {}
    for _, s in ipairs(all) do
        local st = session_state(s)
        local p = prev and prev[s.pid]
        local busy_since = (st == "busy") and ((p and p.state == "busy" and p.busy_since) or now) or nil
        next_prev[s.pid] = { state = st, busy_since = busy_since }
        if prev and p and p.state ~= st then
            if p.state == "wait" then bubble_drop(s.pid, "wait") end
            if st == "wait" then
                notify(s, "wait")
            elseif st == "idle" and p.state == "busy" and p.busy_since
                and now - p.busy_since >= cfg.notify_min_busy then
                notify(s, "done")
            end
        elseif prev and not p and st == "wait" then
            notify(s, "wait")
        end
    end
    if prev then
        for pid in pairs(prev) do if not next_prev[pid] then bubble_drop(pid) end end
    end
    prev = next_prev
end

local panel, panel_render   -- live sessions panel (below)

local function refresh_sessions()
    local term, vs = {}, {}
    local all = scan_sessions()
    for _, s in ipairs(all) do
        if s.vscode then vs[#vs + 1] = s else term[#term + 1] = s end
    end
    sessions, vscode_sessions = term, vs
    detect_changes(all)
    if os.time() - usage_last >= cfg.usage_interval then refresh_usage() end
    render_widgets()
    if panel and panel.visible then panel_render() end
end

-- React to session file changes right away (status flips are written there);
-- the timer is the fallback and keeps durations in the panel fresh.
local refresh_soon
do
    local pending = false
    refresh_soon = function()
        if pending then return end
        pending = true
        gears.timer.start_new(0.25, function() pending = false; refresh_sessions(); return false end)
    end
end

local dir_monitor
pcall(function()
    dir_monitor = lgi.Gio.File.new_for_path(SESS_DIR):monitor_directory(lgi.Gio.FileMonitorFlags.NONE)
    dir_monitor.on_changed = function() refresh_soon() end
end)

---------------------------------------------------------------------------
-- Shared bits
---------------------------------------------------------------------------
local function button(label, fn, tip)
    local text = wibox.widget { markup = label, halign = "center", widget = wibox.widget.textbox }
    local w = wibox.widget {
        {
            text,
            left = dpi(8), right = dpi(8), top = dpi(2), bottom = dpi(2),
            widget = wibox.container.margin,
        },
        bg     = C.bg1,
        shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    w.label = text
    w:buttons { awful.button({}, 1, fn) }
    if tip then awful.tooltip { objects = { w }, text = tip } end
    return w
end

-- Terminal sessions and VS Code sessions, each group closed by a horizontal
-- line (the last one sets off the token usage). row(sess) makes a session's widget.
local function session_groups(row, indent)
    local list = wibox.widget { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    for _, k in ipairs { { "Terminal", sessions }, { "VS Code", vscode_sessions } } do
        if #k[2] > 0 then
            list:add(wibox.widget {
                {
                    markup = string.format('<span foreground="%s" size="small">%s · %d</span>', C.idle, k[1], #k[2]),
                    widget = wibox.widget.textbox,
                },
                left = indent, widget = wibox.container.margin,
            })
            for _, s in ipairs(by_state(k[2])) do list:add(row(s)) end
            local last = k[2] == vscode_sessions or #vscode_sessions == 0
            list:add(wibox.widget {
                { bg = C.idle, forced_height = math.max(1, dpi(1)), widget = wibox.container.background },
                top = dpi(4), bottom = last and 0 or dpi(4), widget = wibox.container.margin,
            })
        end
    end
    return #list.children > 0 and list or nil
end

---------------------------------------------------------------------------
-- Quick-ask popup
---------------------------------------------------------------------------
local chat = { turns = {}, sid = nil, running = false, use_clip = false, pid = nil,
               model_i = 1, use_tools = false }
local popup, transcript_box, prompt_box, status_box, codebar, stop_btn

-- Minimal markdown → Pango: ```code```, `code`, **bold**, # headings.
-- somewm's text renderer takes the font (weight/family) of the first run for
-- the whole textbox and only honours per-run colours, so emphasis is colour.
-- Fenced blocks get a [n] label matching the Copy buttons / Ctrl+n.
local function md_to_markup(text, number_blocks)
    local out, in_code, n = {}, false, 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        if line:match("^%s*```") then
            in_code = not in_code
            if in_code and number_blocks then
                n = n + 1
                out[#out + 1] = string.format('<span foreground="%s" size="small">[%d] %s</span>',
                    C.idle, n, esc(line:match("```%s*(%S*)") or ""))
            end
        elseif in_code then
            out[#out + 1] = string.format('<span foreground="%s">    %s</span>', C.code, esc(line))
        else
            local l = esc(line):gsub("^(%s*)[-*] ", "%1• ")
            l = l:gsub("`([^`]+)`", function(c)
                return string.format('<span foreground="%s">%s</span>', C.code, c)
            end)
            l = l:gsub("%*%*(.-)%*%*", '<span foreground="' .. C.bright .. '">%1</span>')
            l = l:gsub("^#+%s*(.*)$", '<span foreground="' .. C.brand .. '">%1</span>')
            out[#out + 1] = l
        end
    end
    return table.concat(out, "\n")
end

local function code_blocks(text)
    local blocks, cur = {}, nil
    for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
        if line:match("^%s*```") then
            if cur then blocks[#blocks + 1] = table.concat(cur, "\n"); cur = nil else cur = {} end
        elseif cur then
            cur[#cur + 1] = line
        end
    end
    if cur and #cur > 0 then blocks[#blocks + 1] = table.concat(cur, "\n") end
    return blocks
end

local function last_answer()
    for i = #chat.turns, 1, -1 do
        if chat.turns[i].role == "assistant" then return chat.turns[i].text end
    end
end

local function transcript_markup()
    if #chat.turns == 0 then
        return string.format('<span foreground="%s">Ask anything. Enter to send, Esc to close.%s</span>',
            C.idle, chat.use_clip and "\nClipboard will be attached as context." or "")
    end
    local parts = {}
    local last_a
    for i = #chat.turns, 1, -1 do
        if chat.turns[i].role == "assistant" then last_a = i break end
    end
    for i, t in ipairs(chat.turns) do
        if t.role == "user" then
            parts[#parts + 1] = string.format('<span foreground="%s">You</span>  %s%s',
                C.brand, esc(t.text),
                t.clip and string.format(' <span foreground="%s" size="small">(+clipboard)</span>', C.idle) or "")
        else
            local body = t.text ~= "" and md_to_markup(t.text, i == last_a) or
                string.format('<span foreground="%s">…</span>', C.idle)
            if t.error then body = string.format('<span foreground="%s">%s</span>', C.wait, esc(t.text)) end
            if t.stopped then
                body = body .. string.format('\n<span foreground="%s" size="small">(stopped)</span>', C.idle)
            end
            parts[#parts + 1] = body
        end
    end
    return table.concat(parts, "\n\n")
end

local function set_status(text)
    if status_box then
        status_box:set_markup(string.format('<span foreground="%s" size="small">%s</span>', C.idle, esc(text or "")))
    end
end

local function idle_status()
    set_status(chat.sid and ("session " .. chat.sid:sub(1, 8) .. " · follow-ups continue it") or "")
end

-- Scrolling: somewm's layout engine doesn't run custom widget layouts, so
-- render only the window of lines that fits (measured with Pango) and let
-- the mouse wheel / PgUp / PgDn move it. chat.skip = lines hidden below.
local Pango, PangoCairo = lgi.Pango, lgi.PangoCairo
local measure_layout
local line_h, line_h_n = {}, 0
local function measure(markup, width)
    if not measure_layout then
        measure_layout = Pango.Layout.new(PangoCairo.FontMap.get_default():create_context())
        measure_layout:set_font_description(Pango.FontDescription.from_string(beautiful.font or "sans 10"))
        measure_layout:set_wrap("WORD_CHAR")
    end
    local key = width .. "\0" .. markup
    if line_h[key] then return line_h[key] end
    line_h_n = line_h_n + 1
    if line_h_n > 2000 then line_h, line_h_n = {}, 0 end   -- streamed tokens make a new key each
    measure_layout:set_width(width * Pango.SCALE)
    measure_layout:set_markup(markup ~= "" and markup or " ", -1)
    local _, h = measure_layout:get_pixel_size()
    line_h[key] = h
    return h
end

chat.skip = 0
local function window_markup()
    local full = transcript_markup()
    local lines = {}
    for l in (full .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
    local max_h = math.floor(awful.screen.focused().workarea.height * 0.6)
    local width = cfg.width - 2 * dpi(12)
    chat.skip = math.max(0, math.min(chat.skip, #lines - 1))
    local last = #lines - chat.skip
    local more_up = string.format('<span foreground="%s" size="small">↑ more above (scroll / PgUp)</span>', C.idle)
    local more_dn = string.format('<span foreground="%s" size="small">↓ more below (scroll / PgDn)</span>', C.idle)
    local budget = max_h - (chat.skip > 0 and measure(more_dn, width) or 0)
    local first, used = last + 1, 0
    while first > 1 do
        local h = measure(lines[first - 1], width)
        if used + h > budget and first <= last then break end
        used, first = used + h, first - 1
    end
    if first > 1 then
        -- make room for the "more above" hint
        local hint_h = measure(more_up, width)
        while first <= last and used + hint_h > budget do
            used, first = used - measure(lines[first], width), first + 1
        end
    end
    local out = {}
    if first > 1 then out[#out + 1] = more_up end
    for i = first, last do out[#out + 1] = lines[i] end
    if chat.skip > 0 then out[#out + 1] = more_dn end
    chat.total_lines = #lines
    chat.page = math.max(3, last - first)
    return table.concat(out, "\n")
end

local function copy_block(i)
    local b = code_blocks(last_answer())[i]
    if not b then return false end
    awful.spawn({ "wl-copy", "--", b })
    set_status(string.format("code block %d copied", i))
    return true
end

-- Copy buttons for the code blocks of the last answer (no full rebuild, so
-- whatever is typed in the prompt survives).
local codebar_n = -1
local function update_codebar()
    if not codebar then return end
    local blocks = code_blocks(last_answer())
    if #blocks == codebar_n then return end
    codebar_n = #blocks
    codebar:reset()
    if #blocks == 0 then return end
    codebar:add(wibox.widget {
        markup = string.format('<span foreground="%s" size="small">Copy code</span>', C.idle),
        valign = "center", widget = wibox.widget.textbox,
    })
    for i = 1, math.min(#blocks, 9) do
        codebar:add(button(tostring(i), function() copy_block(i) end,
            string.format("Copy code block %d (Ctrl+%d)", i, i)))
    end
end

local function update_transcript()
    if transcript_box then transcript_box:set_markup(window_markup()) end
    update_codebar()
end

local function scroll(n)
    chat.skip = math.max(0, math.min((chat.skip or 0) + n, (chat.total_lines or 1) - 1))
    update_transcript()
end

local function set_running(on)
    chat.running = on
    if stop_btn then stop_btn.visible = on end
end

local function kill_running()
    chat.gen = (chat.gen or 0) + 1   -- invalidates callbacks of the killed run
    if chat.pid then
        awful.spawn({ "pkill", "-TERM", "-P", tostring(chat.pid) })
        awful.spawn({ "kill", "-TERM", tostring(chat.pid) })
        chat.pid = nil
    end
    set_running(false)
end

local function stop_answer()
    if not chat.running then return end
    kill_running()
    local t = chat.turns[#chat.turns]
    if t and t.role == "assistant" then
        t.stopped = true
        if t.text == "" then t.text = "…" end
    end
    update_transcript()
    idle_status()
end

-- awesome.restart() is an in-process reload: kill the streaming pipeline
-- synchronously so it doesn't outlive the Lua state that reads it, and drop
-- the GIO directory monitor and animation timer.
awesome.connect_signal("exit", function()
    if chat.pid then
        os.execute("pkill -TERM -P " .. tonumber(chat.pid) .. "; kill -TERM " .. tonumber(chat.pid) .. " 2>/dev/null")
    end
    if dir_monitor then pcall(function() dir_monitor:cancel() end) end
    if anim.timer then anim.timer:stop() end
    if bubble.ticker then bubble.ticker:stop() end
    if bubble.popup then bubble.popup.visible = false end
end)

local start_prompt   -- forward decl

local function send(question, clip)
    local prompt_text = question
    if clip and clip ~= "" then
        prompt_text = "Context (from my clipboard):\n```\n" .. clip .. "\n```\n\n" .. question
    end
    chat.skip = 0
    line_h, line_h_n = {}, 0
    chat.gen = (chat.gen or 0) + 1
    local gen = chat.gen
    table.insert(chat.turns, { role = "user", text = question, clip = clip and clip ~= "" })
    local answer = { role = "assistant", text = "" }
    table.insert(chat.turns, answer)
    update_transcript()
    set_status("thinking…")
    set_running(true)

    local tools = chat.use_tools and cfg.ro_tools or cfg.tools
    local args = { "claude", "-p", "--output-format", "stream-json", "--verbose",
        "--include-partial-messages", "--tools", tools }
    if tools ~= "" then table.insert(args, "--allowedTools"); table.insert(args, tools) end
    table.insert(args, "--append-system-prompt")
    table.insert(args, "You are a quick desktop assistant opened from a status bar. Be concise; "
        .. "prefer short answers and short code snippets. The user runs Arch Linux "
        .. "with the somewm (AwesomeWM-on-Wayland) compositor.")
    local model = cfg.models[chat.model_i]
    if model == nil or model == "default" then model = cfg.model end
    if model then table.insert(args, "--model"); table.insert(args, model) end
    if chat.sid then table.insert(args, "--resume"); table.insert(args, chat.sid) end
    table.insert(args, "--")
    table.insert(args, prompt_text)

    -- jq flattens the event stream into one line per event; newlines in text
    -- deltas become \x1f and are restored here.
    local jq = [[
if .type == "system" and .subtype == "init" then "S " + .session_id
elif .type == "stream_event" and .event.type == "content_block_delta" and .event.delta.type == "text_delta"
  then "D " + (.event.delta.text | gsub("\n"; "\u001f"))
elif .type == "stream_event" and .event.type == "content_block_start" and .event.content_block.type == "tool_use"
  then "T " + .event.content_block.name
elif .type == "result" then "R " + (.subtype // "") + " " + ((.is_error // false) | tostring) + " "
  + ((.result // "") | tostring | gsub("\n"; "\u001f"))
else empty end]]
    local quoted = {}
    for i, a in ipairs(args) do quoted[i] = "'" .. a:gsub("'", "'\\''") .. "'" end
    local cmd = "cd '" .. cfg.ask_cwd:gsub("'", "'\\''") .. "' && " .. table.concat(quoted, " ")
        .. " 2>&1 | jq --unbuffered -R -r 'fromjson? // (\"E \" + .) | if type == \"object\" then (" .. jq:gsub("'", "'\\''") .. ") else . end'"

    local got_result = false
    chat.pid = awful.spawn.with_line_callback({ "sh", "-c", cmd }, {
        stdout = function(line)
            if chat.gen ~= gen then return end   -- stale run (New/Stop/close while streaming)
            local kind, rest = line:sub(1, 1), line:sub(3)
            if kind == "S" then
                chat.sid = rest
            elseif kind == "D" then
                if answer.after_tool then
                    if answer.text ~= "" and not answer.text:match("\n$") then answer.text = answer.text .. "\n\n" end
                    answer.after_tool = nil
                    set_status("writing…")
                end
                answer.text = answer.text .. rest:gsub("\31", "\n")
                update_transcript()
            elseif kind == "T" then
                answer.after_tool = true
                set_status("using " .. rest .. "…")
            elseif kind == "R" then
                got_result = true
                local subtype, is_err, res = rest:match("^(%S*) (%S+) ?(.*)$")
                if is_err == "true" or (subtype and subtype ~= "success") then
                    answer.error = true
                    answer.text = (res and res ~= "" and res:gsub("\31", "\n")) or ("error: " .. tostring(subtype))
                elseif answer.text == "" and res then
                    answer.text = res:gsub("\31", "\n")
                end
                update_transcript()
            elseif kind == "E" and not line:match("^E %s*$") then
                answer.err_lines = (answer.err_lines or "") .. rest .. "\n"
            end
        end,
        exit = function()
            if chat.gen ~= gen then return end
            chat.pid = nil
            set_running(false)
            if not got_result and answer.text == "" then
                answer.error = true
                answer.text = answer.err_lines or "claude exited without an answer"
            end
            update_transcript()
            idle_status()
            if popup and popup.visible then start_prompt() end
        end,
    })
end

local function submit(q)
    if not q or q:match("^%s*$") then return end
    if chat.use_clip then
        awful.spawn.easy_async({ "wl-paste", "-n", "-t", "text" }, function(out)
            send(q, out:sub(1, cfg.max_clip))
        end)
    else
        send(q)
    end
end

start_prompt = function()
    if not (popup and popup.visible) then return end
    awful.prompt.run {
        prompt       = string.format('<span foreground="%s">❯ </span>', C.accent),
        textbox      = prompt_box,
        bg_cursor    = C.accent,
        exe_callback = submit,
        done_callback = function()
            -- Esc (or Enter on empty input) while idle closes the popup
            if not chat.running and popup and popup.visible and #chat.turns == 0 then
                popup.visible = false
            end
        end,
        keypressed_callback = function(mod, key)
            local ctrl, alt, shift = false, false, false
            for _, m in ipairs(mod) do
                if m == "Control" then ctrl = true elseif m == "Mod1" then alt = true
                elseif m == "Shift" then shift = true end
            end
            if alt and require("kbfix").latin(key):lower() == "m" then
                set_model(chat.model_i + (shift and -1 or 1)); return true
            end
            if key == "Escape" then
                if chat.running then stop_answer(); return true end   -- first Esc stops
                gears.timer.delayed_call(function() if popup then popup.visible = false end end)
            elseif key == "Prior" then
                scroll(chat.page or 10); return true
            elseif key == "Next" then
                scroll(-(chat.page or 10)); return true
            elseif ctrl and key:match("^[1-9]$") then
                copy_block(tonumber(key)); return true
            end
        end,
    }
end

-- What "default" resolves to: cfg.model, else Claude Code's settings.json model.
local function default_model()
    if cfg.model then return cfg.model end
    local f = io.open(os.getenv("HOME") .. "/.claude/settings.json", "r")
    if not f then return nil end
    local m = f:read("*a"):match('"model"%s*:%s*"([^"]+)"')
    f:close()
    return m
end

-- Model switch: one pill per cfg.models entry, active one highlighted.
-- Click picks; Alt+M / Alt+Shift+M in the prompt cycles.
local model_pills = {}
local function paint_model_pills()
    for i, w in ipairs(model_pills) do
        local on = i == chat.model_i
        -- active = thin accent frame on the normal pill (full accent fill was too bright)
        w.bg = C.bg1
        w.border_width = on and dpi(1) or 0
        w.border_color = C.accent
        local m = cfg.models[i]
        local label = m == "default" and ("Default" .. (default_model() and (" (" .. default_model() .. ")") or "")) or (m:gsub("^%l", string.upper))
        w.label:set_markup(string.format('<span foreground="%s">%s</span>',
            on and C.fg or C.idle, gears.string.xml_escape(label)))
    end
end
local function set_model(i)
    chat.model_i = (i - 1) % #cfg.models + 1
    paint_model_pills()
end
local function model_switch()
    model_pills = {}
    local row = wibox.widget { spacing = dpi(4), layout = wibox.layout.fixed.horizontal }
    row:add(wibox.widget { markup = string.format('<span foreground="%s">Model</span>', C.idle),
        valign = "center", widget = wibox.widget.textbox })
    row:add(wibox.widget { forced_width = dpi(4), widget = wibox.container.background })
    for i in ipairs(cfg.models) do
        local w = button("", function() set_model(i) end)
        model_pills[i] = w
        row:add(w)
    end
    paint_model_pills()
    row:buttons {   -- scroll over the row also switches
        awful.button({}, 4, function() set_model(chat.model_i - 1) end),
        awful.button({}, 5, function() set_model(chat.model_i + 1) end),
    }
    awful.tooltip { objects = { row }, text = "Model for the next question (the conversation carries over)\nAlt+M / Alt+Shift+M" }
    return row
end

local function build_content()
    transcript_box = wibox.widget {
        markup = "",
        wrap   = "word_char",
        ellipsize = "none",
        widget = wibox.widget.textbox,
    }
    transcript_box:buttons {
        awful.button({}, 4, function() scroll(3) end),
        awful.button({}, 5, function() scroll(-3) end),
    }
    prompt_box = wibox.widget { widget = wibox.widget.textbox }
    status_box = wibox.widget { widget = wibox.widget.textbox }
    codebar = wibox.widget { spacing = dpi(6), layout = wibox.layout.fixed.horizontal }
    codebar_n = -1

    stop_btn = button(string.format('<span foreground="%s">■ Stop</span>', C.wait),
        stop_answer, "Stop the answer (Esc)")
    stop_btn.visible = chat.running

    local header = wibox.widget {
        {
            { image = SPARK.brand, forced_width = dpi(16), forced_height = dpi(16),
              valign = "center", widget = wibox.widget.imagebox },
            { markup = "<b>Claude</b>", widget = wibox.widget.textbox },
            spacing = dpi(8),
            layout  = wibox.layout.fixed.horizontal,
        },
        nil,
        {
            stop_btn,
            button("Copy", function()
                local a = last_answer()
                if a then awful.spawn({ "wl-copy", "--", a }); set_status("answer copied") end
            end, "Copy the last answer"),
            button("New", function()
                kill_running()
                chat.turns, chat.sid, chat.skip = {}, nil, 0
                update_transcript(); idle_status()
            end, "Start a new conversation"),
            button("Terminal", function()
                if chat.sid then
                    spawn_terminal("claude --resume " .. chat.sid)
                else
                    spawn_terminal("claude")
                end
                if popup then popup.visible = false end
            end, "Continue this conversation in an interactive claude session"),
            spacing = dpi(6),
            layout  = wibox.layout.fixed.horizontal,
        },
        layout = wibox.layout.align.horizontal,
    }

    local clip_btn, tools_btn
    clip_btn = button(chat.use_clip and "Clipboard: on" or "Clipboard: off", function()
        chat.use_clip = not chat.use_clip
        clip_btn.label:set_markup(chat.use_clip and "Clipboard: on" or "Clipboard: off")
        update_transcript()
    end, "Attach the clipboard text as context to the next question")
    tools_btn = button(chat.use_tools and "Tools: read-only" or "Tools: off", function()
        chat.use_tools = not chat.use_tools
        tools_btn.label:set_markup(chat.use_tools and "Tools: read-only" or "Tools: off")
    end, "Let quick-ask read files and search the web (" .. cfg.ro_tools .. ")")

    local footer = wibox.widget {
        status_box,
        nil,
        { clip_btn, tools_btn, spacing = dpi(6), layout = wibox.layout.fixed.horizontal },
        layout = wibox.layout.align.horizontal,
    }

    local content = wibox.widget {
        {
            header,
            transcript_box,
            codebar,
            {
                { prompt_box, margins = dpi(8), widget = wibox.container.margin },
                bg     = C.bg1,
                shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(6)) end,
                widget = wibox.container.background,
            },
            model_switch(),
            footer,
            spacing = dpi(10),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(12),
        widget  = wibox.container.margin,
    }
    update_transcript()
    if chat.running then set_status("thinking…") else idle_status() end
    return content
end

function M.toggle(s)
    s = s or awful.screen.focused()
    if panel and panel.visible then panel.visible = false end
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
        require("ui").track(popup, "claude")
        require("mousewarp").attach(popup)   -- centre pointer on open, back to the window on close
        popup:connect_signal("property::visible", function()
            if not popup.visible then awful.keygrabber.stop() end
        end)
    end
    if popup.visible then
        popup.visible = false
        return
    end
    popup.screen = s
    popup.widget = build_content()
    local wa, bw = s.workarea, popup.border_width or 0
    popup.x = wa.x + math.floor((wa.width - cfg.width - 2 * bw) / 2)
    popup.y = wa.y + dpi(6)
    popup.visible = true
    start_prompt()
end

---------------------------------------------------------------------------
-- Live sessions panel (right click)
---------------------------------------------------------------------------
local STATE_COLOR = { wait = "wait", busy = "busy", idle = "idle" }
local STATE_WORD  = { wait = "needs you", busy = "working", idle = "idle" }

local pencils = {}   -- colour -> icon
local function pencil(color)
    pencils[color] = pencils[color] or gears.color.recolor_image(gears.surface.load_uncached(
        gears.filesystem.get_configuration_dir() .. "icons/pencil.svg"), color)
    return pencils[color]
end

local renaming = nil      -- { sid, box } while a name is being edited
local keep_open = false   -- Esc just ended an edit: it must not close the panel too

local function stop_rename()
    if not renaming then return end
    renaming = nil
    awful.keygrabber.stop()
end

local function start_rename(sess)
    stop_rename()
    renaming = { sid = sess.sid, box = wibox.widget.textbox() }
    local this = renaming
    panel.widget = M._panel_content()
    awful.prompt.run {
        textbox      = this.box,
        text         = sess.name,
        bg_cursor    = C.accent,
        exe_callback = function(name) rename_session(sess, name) end,
        keypressed_callback = function(_, key)
            if key == "Escape" then
                keep_open = true
                gears.timer.start_new(0.2, function() keep_open = false; return false end)
            end
        end,
        done_callback = function()
            if renaming == this then renaming = nil end
            if panel.visible then refresh_sessions() end
        end,
    }
end

-- clicking a window ends the edit, otherwise typing would still land in it
client.connect_signal("button::press", function()
    if renaming then panel.visible = false end
end)

local function panel_row(sess)
    local st = session_state(sess)
    local col = C[STATE_COLOR[st]]
    local small = function(text, color)
        return wibox.widget {
            markup = string.format('<span foreground="%s" size="small">%s</span>', color or C.idle, esc(text)),
            widget = wibox.widget.textbox,
        }
    end
    local meta = STATE_WORD[st] .. (sess.since and (" · " .. duration(sess.since)) or "")
    local sc = usage and sess.sid and usage.sess[sess.sid]
    if sc then meta = meta .. " · " .. fmt_tokens(fresh(sc)) .. " tok · " .. usd(sc) end
    local editing = renaming and renaming.sid == sess.sid
    local lines = {
        {
            {
                { markup = string.format('<span foreground="%s">●</span>', col), widget = wibox.widget.textbox },
                right = dpi(8), widget = wibox.container.margin,
            },
            editing and renaming.box or {
                markup = string.format('<span foreground="%s">%s</span>', C.fg, esc(sess.name)),
                ellipsize = "end", widget = wibox.widget.textbox,
            },
            not editing and small(meta, st == "idle" and C.idle or col) or nil,
            spacing = dpi(8),
            layout  = wibox.layout.align.horizontal,
        },
        small(editing and "Enter = save · Esc = cancel" or short_path(sess.cwd)),
        spacing = dpi(1),
        layout  = wibox.layout.fixed.vertical,
    }
    if st == "wait" and sess.detail then
        table.insert(lines, 3, small("waiting: " .. sess.detail, C.wait))
    end
    -- the pencil sits beside the clickable part, so it never triggers a jump
    local body = wibox.widget {
        lines,
        left = dpi(10), right = dpi(4), top = dpi(6), bottom = dpi(6),
        widget = wibox.container.margin,
    }
    local pen
    if sess.sid and not editing then
        local icon = wibox.widget {
            forced_width = dpi(14), forced_height = dpi(14), valign = "center",
            widget = wibox.widget.imagebox,
        }
        local function paint(color) icon.image = pencil(color) end
        paint(C.idle)
        pen = wibox.widget {
            { icon, valign = "center", widget = wibox.container.place },
            left = dpi(6), right = dpi(10), widget = wibox.container.margin,
        }
        pen:connect_signal("mouse::enter", function() paint(C.accent) end)
        pen:connect_signal("mouse::leave", function() paint(C.idle) end)
        pen:buttons { awful.button({}, 1, function() start_rename(sess) end) }
    end
    local row = wibox.widget {
        { nil, body, pen, layout = wibox.layout.align.horizontal },
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    row:connect_signal("mouse::enter", function() row.bg = C.bg1 end)
    row:connect_signal("mouse::leave", function() row.bg = nil end)
    if editing then return row end
    body:buttons {
        awful.button({}, 1, function()
            panel.visible = false
            jump_to(sess)
        end),
        awful.button({}, 3, function()
            panel.visible = false
            if sess.sid then awful.spawn({ "wl-copy", "--", "claude --resume " .. sess.sid }) end
        end),
    }
    return row
end

local function panel_content()
    local busy, wait = summary()
    local total = #sessions + #vscode_sessions
    local head = string.format('<span foreground="%s" size="small">%d session%s · %d working · %d waiting</span>',
        C.idle, total, total == 1 and "" or "s", busy, wait)
    local usage_text = table.concat(usage_lines(), "\n")
    local list = session_groups(panel_row, dpi(10)) or wibox.widget {
        markup = string.format('<span foreground="%s">No Claude Code sessions running</span>', C.idle),
        align = "center", widget = wibox.widget.textbox,
    }
    local function act(fn) return function() panel.visible = false; fn() end end
    return wibox.widget {
        {
            {
                {
                    { image = SPARK.brand, forced_width = dpi(16), forced_height = dpi(16),
                      valign = "center", widget = wibox.widget.imagebox },
                    { markup = "<b>Claude sessions</b>", widget = wibox.widget.textbox },
                    spacing = dpi(8),
                    layout  = wibox.layout.fixed.horizontal,
                },
                nil,
                { markup = head, valign = "center", widget = wibox.widget.textbox },
                layout = wibox.layout.align.horizontal,
            },
            list,
            {
                markup = string.format('<span foreground="%s">%s</span>', C.fg, esc(usage_text)),
                font   = cfg.usage_font,
                widget = wibox.widget.textbox,
            },
            {
                button("Quick ask", act(function() M.toggle() end), "Mod4+a"),
                button("New session", act(function() spawn_terminal("claude") end)),
                button("Continue last", act(function() spawn_terminal("claude --continue") end)),
                spacing = dpi(6),
                layout  = wibox.layout.fixed.horizontal,
            },
            spacing = dpi(10),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(12),
        widget  = wibox.container.margin,
    }
end

M._panel_content = panel_content

panel_render = function()
    if not panel or renaming then return end   -- a redraw would drop the text being typed
    panel.widget = panel_content()
end

function M.toggle_panel()
    if not panel then
        panel = awful.popup {
            widget        = wibox.widget.textbox(),
            ontop         = true,
            visible       = false,
            minimum_width = cfg.panel_width,
            maximum_width = cfg.panel_width,
            bg            = beautiful.bg_normal,
            border_width  = dpi(2),
            border_color  = C.accent,
            shape         = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        panel:connect_signal("mouse::leave", function()
            if not renaming then panel.visible = false end
        end)
        panel:connect_signal("property::visible", function()
            if not panel.visible then stop_rename() end
        end)
        require("escclose").register(panel, function()
            if not keep_open then panel.visible = false end
        end)
        require("ui").track(panel, "claude")
    end
    if panel.visible then panel.visible = false return end
    if popup and popup.visible then popup.visible = false end
    refresh_sessions()
    local s = mouse.screen or awful.screen.focused()
    local wa, bw = s.workarea, panel.border_width or 0
    local width = cfg.panel_width + 2 * bw
    local x = mouse.coords().x - math.floor(width / 2)
    panel.screen = s
    panel_render()
    panel.x = math.max(wa.x + dpi(6), math.min(x, wa.x + wa.width - width - dpi(6)))
    panel.y = wa.y + dpi(6)
    panel.visible = true
end

---------------------------------------------------------------------------
-- Bar widget
---------------------------------------------------------------------------
local function first_waiting()
    for _, s in ipairs(all_sessions()) do
        if session_state(s) == "wait" then return s end
    end
end

-- scroll on the icon: step through sessions, jumping to each
local cycle_i = 0
local function cycle(step)
    local all = all_sessions()
    if #all == 0 then return end
    cycle_i = (cycle_i - 1 + step) % #all + 1
    jump_to(all[cycle_i])
end

function M.widget()
    local icon  = wibox.widget { image = anim_image(), resize = true, widget = wibox.widget.imagebox }
    -- ellipsize none: somewm measures the badge too narrow after markup changes
    -- and would show "…" instead of the counts
    local badge = wibox.widget { ellipsize = "none", widget = wibox.widget.textbox }
    local tokens = wibox.widget { ellipsize = "none", visible = false, widget = wibox.widget.textbox }
    local icon_box = wibox.widget { icon, top = dpi(5), bottom = dpi(5), widget = wibox.container.margin }
    local w = wibox.widget {
        {
            icon_box,
            badge,
            tokens,
            spacing = dpi(3),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(4), right = dpi(4),
        widget = wibox.container.margin,
    }
    w.icon, w.badge, w.tokens = icon, badge, tokens
    widgets[w] = true
    icon_box:buttons { awful.button({}, 1, function() M.toggle() end) }
    tokens:buttons { awful.button({}, 1, function() refresh_usage(); M.toggle_panel() end) }
    badge:buttons {
        awful.button({}, 1, function()
            local s = first_waiting()
            if s then jump_to(s) else M.toggle_panel() end
        end),
    }
    w:buttons {
        awful.button({}, 2, function() spawn_terminal("claude") end),
        awful.button({}, 3, function() M.toggle_panel() end),
        awful.button({}, 4, function() cycle(-1) end),
        awful.button({}, 5, function() cycle(1) end),
    }
    -- session list above the tooltip's own text (token usage)
    local tip_rows = wibox.widget { layout = wibox.layout.fixed.vertical }
    local tip = awful.tooltip {
        objects = { w },
        timer_function = function()
            tip_rows:reset()
            tip_rows:add(session_groups(function(s)
                local st = session_state(s)
                return wibox.widget {
                    markup = string.format('<span foreground="%s">●</span> %s%s', C[STATE_COLOR[st]], esc(s.name),
                        st == "idle" and "" or string.format('  <span foreground="%s">%s</span>',
                            C[STATE_COLOR[st]], STATE_WORD[st])),
                    widget = wibox.widget.textbox,
                }
            end, 0) or wibox.widget { text = "No Claude Code sessions", widget = wibox.widget.textbox })
            return esc(table.concat(usage_lines(), "\n"))   -- set as markup
        end,
    }
    tip.marginbox.widget = wibox.widget {
        tip_rows, tip.textbox, spacing = dpi(8), layout = wibox.layout.fixed.vertical,
    }
    M._tip = tip
    render_widgets()
    return w
end

-- Open the popup and ask straight away (for keybindings / scripts).
function M.ask(question, with_clip)
    if not (popup and popup.visible) then M.toggle() end
    awful.keygrabber.stop()
    if prompt_box then prompt_box:set_markup("") end
    if with_clip then
        awful.spawn.easy_async({ "wl-paste", "-n", "-t", "text" }, function(out)
            send(question, out:sub(1, cfg.max_clip))
        end)
    else
        send(question)
    end
end

M.sessions = function() return sessions end
M.vscode_sessions = function() return vscode_sessions end
M._scroll = function(n) scroll(n) end
M._anim = function() return anim.mode, anim.frame end
M._notify = notify
M.jump_to = jump_to
M._start_rename = start_rename
M._panel = function() return panel, renaming end
M._client_for = client_for_session
M._tilix_id = tilix_id

gears.timer { timeout = 3, autostart = true, call_now = true, callback = refresh_sessions }

-- live accent change: re-render the frames in the new colour and redraw
require("ui").on_accent(function(color)
    build_frames()
    paint_icons()
    -- quick-ask popup and sessions panel follow the accent (bubble keeps brand)
    if popup then popup.border_color = color end
    if panel then panel.border_color = color end
end)

return M
