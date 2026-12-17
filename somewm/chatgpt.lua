-- chatgpt.lua: ChatGPT in the bar, through OpenAI's Codex CLI (part of the plan).
--
--   mark                grey = idle, turning = a session is working,
--                       red = one waits for you
--   badge               sessions open in terminals; red = how many wait for you
--   (12%)               used share of the plan limit closest to running out
--
--   mark left / Mod4+g        quick-ask popup (codex exec, read-only sandbox)
--   numbers left, right       panel: sessions (click = jump, ✎ = rename), recent
--                             ones (click = resume), plan limits
--   middle click              new `codex` in a terminal
--
-- Quick-ask and codex sessions use the plan's Codex limits; chats on
-- chatgpt.com are counted separately by OpenAI and are not shown.
-- Data comes from chatgpt-status.py. Quick-ask window: askpopup.lua.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi
local lgi       = require("lgi")
local cairo     = lgi.cairo
local ui        = require("ui")
local askpopup  = require("askpopup")
local button    = askpopup.button
local esc       = gears.string.xml_escape

local M = {}

local P = ui.C
local C = {
    accent = P.accent,
    brand  = "#10a37f",   -- OpenAI green
    idle   = P.dim,
    busy   = "#10a37f",
    wait   = P.red,
    warn   = P.orange,
    fg     = P.fg,
    bg1    = P.bg1,
    code   = P.lime,
    bright = P.yellow,
}
ui.bind(C, "accent")

local HOME = os.getenv("HOME")
local cfg = {
    terminal    = "tilix",
    cwd         = HOME .. "/claude",   -- new sessions start here
    ask_cwd     = HOME,                -- quick-ask runs here
    models      = { "default" },       -- pills; more are added from the plan's model list
    max_models  = 4,
    effort      = "low",               -- quick-ask reasoning effort to start with (saves plan limit)
    width       = dpi(600),
    panel_width = dpi(440),
    max_clip    = 20000,
    recent      = 5,                   -- past sessions in the panel
    poll        = 5,                   -- s between session checks while some are open
    poll_idle   = 15,                  -- ... and while none are
    full_every  = 300,                 -- s between plan limit checks
}

function M.setup(args) for k, v in pairs(args or {}) do cfg[k] = v end end

---------------------------------------------------------------------------
-- Mark: six interlocked strokes, turned by a sixth while a session works
---------------------------------------------------------------------------
local PX, FRAMES = 64, 6
local function mark(color, angle)
    local img = cairo.ImageSurface(cairo.Format.ARGB32, PX, PX)
    local cr = cairo.Context(img)
    cr:translate(PX / 2, PX / 2)
    cr:set_source(gears.color(color))
    cr:set_line_width(PX * 0.085)
    cr:set_line_cap("ROUND")
    cr:set_line_join("ROUND")
    for i = 0, 5 do
        cr:save()
        cr:rotate(angle + i * math.pi / 3)
        cr:arc(0, -PX * 0.25, PX * 0.19, -math.pi * 0.98, math.pi * 0.17)
        cr:line_to(PX * 0.0, -PX * 0.02)
        cr:stroke()
        cr:restore()
    end
    return img
end
local MARK = { brand = mark(C.brand, 0), idle = mark(C.idle, 0), wait = mark(C.wait, 0), busy = {} }
for i = 1, FRAMES do MARK.busy[i] = mark(C.busy, (i - 1) * math.pi / 3 / FRAMES) end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------
local HELPER = gears.filesystem.get_configuration_dir() .. "chatgpt-status.py"
local st = { account = nil, plan = nil, limits = {}, sessions = {}, recent = {}, err = nil }
local widgets = setmetatable({}, { __mode = "k" })
local panel, panel_render
local full_at = 0

local function count(state)
    local n = 0
    for _, s in ipairs(st.sessions) do if s.state == state then n = n + 1 end end
    return n
end

local function tightest()
    local top
    for _, l in ipairs(st.limits) do if not top or l.used > top then top = l.used end end
    return top
end

local function limit_color(used)
    return used >= 90 and C.wait or used >= 75 and C.warn or C.idle
end

local frame, anim = 1, nil
local function mark_image()
    if count("wait") > 0 then return MARK.wait end
    if count("busy") > 0 then return MARK.busy[frame] end
    return MARK.idle
end
local function paint_marks() for w in pairs(widgets) do w.icon.image = mark_image() end end

local function render()
    local wait, n, used = count("wait"), #st.sessions, tightest()
    local busy = wait == 0 and count("busy") > 0
    if busy and not anim then
        anim = gears.timer { timeout = 0.12, autostart = true, callback = function()
            frame = frame % FRAMES + 1
            paint_marks()
        end }
    elseif not busy and anim then
        anim:stop()
        anim = nil
    end
    paint_marks()
    for w in pairs(widgets) do
        w.badge:set_markup(wait > 0 and string.format('<span foreground="%s"><b>%d</b></span>', C.wait, wait)
            or n > 0 and string.format('<span foreground="%s">%d</span>', C.idle, n) or "")
        w.badge.visible = n > 0
        w.limit:set_markup(used and string.format('<span foreground="%s">(%d%%)</span>', limit_color(used), used) or "")
        w.limit.visible = used ~= nil
    end
    if panel and panel.visible then panel_render() end
end

local function split(line)
    local f = {}
    for v in (line .. "\t"):gmatch("(.-)\t") do f[#f + 1] = v end
    return f
end

local function parse(out, mode)
    local s = { limits = {}, sessions = {}, recent = {}, models = {} }
    for line in out:gmatch("[^\n]+") do
        local f = split(line)
        if f[1] == "A" then s.account, s.plan = f[2], f[3]
        elseif f[1] == "L" then
            s.limits[#s.limits + 1] = { used = tonumber(f[2]) or 0, mins = tonumber(f[3]), reset = tonumber(f[4]) }
        elseif f[1] == "M" then s.models[#s.models + 1] = f[2]
        elseif f[1] == "S" then
            s.sessions[#s.sessions + 1] = { pid = tonumber(f[2]), state = f[3], id = f[4] ~= "" and f[4] or nil,
                cwd = f[5], name = f[6], at = tonumber(f[7]) }
        elseif f[1] == "R" then
            s.recent[#s.recent + 1] = { id = f[2], cwd = f[3], name = f[4], at = tonumber(f[5]) }
        elseif f[1] == "E" then s.err = f[2] end
    end
    if s.account == "missing" then
        st.account, st.limits, st.sessions, st.recent = "missing", {}, {}, {}
        return
    end
    st.sessions = s.sessions
    if mode ~= "poll" then st.recent = s.recent end
    if mode == "full" and s.account then
        st.account, st.plan, st.err = s.account, s.plan, s.err
        -- a failed check (offline) keeps the last known limits
        if #s.limits > 0 or s.account ~= "in" then st.limits = s.limits end
        local models = { "default" }
        for i = 2, #s.models do   -- the first one is the default
            if #models < cfg.max_models then models[#models + 1] = s.models[i] end
        end
        cfg.models, st.default_model = models, s.models[1]
    elseif mode == "full" then
        st.err = s.err or "no answer from Codex"
    end
end

local running = {}
local function refresh(mode)
    if running[mode] then return end
    running[mode] = true
    if mode == "full" then full_at = os.time() end
    awful.spawn.easy_async({ "python3", "-I", HELPER, mode }, function(out)
        running[mode] = nil
        parse(out, mode)
        render()
    end)
end

---------------------------------------------------------------------------
-- Text
---------------------------------------------------------------------------
local STATE = { wait = { "needs you", C.wait }, busy = { "working", C.busy }, idle = { "idle", C.idle } }

local function limit_name(mins)
    if not mins then return "Limit" end
    if mins % 1440 ~= 0 then return string.format("%g hours", math.floor(mins / 6 + 0.5) / 10) end
    local d = mins / 1440
    return d == 7 and "Week" or d >= 28 and d <= 31 and "Month" or d .. " days"
end

local function reset_text(at)
    if not at then return "" end
    if at <= os.time() then return "resets now" end
    local fmt = os.date("%F", at) == os.date("%F") and "%H:%M"
        or at - os.time() < 6 * 86400 and "%a %H:%M" or "%d %b"
    return "resets " .. os.date(fmt, at)
end

local function ago(at)
    if not at then return "" end
    local s = math.max(0, os.time() - at)
    return s < 3600 and math.floor(s / 60) .. "m" or s < 86400 and math.floor(s / 3600) .. "h"
        or math.floor(s / 86400) .. "d"
end

-- What stands in for the limits while there are none to show
local function notice()
    if st.account == "missing" then return "Codex is not installed:  sudo pacman -S openai-codex" end
    if st.account == "out" then return "Not signed in. Click the icon to sign in with ChatGPT." end
    if st.err then return st.err end
    if not st.account then return "Checking…" end
    if #st.limits == 0 then return "No limits reported for this plan" end
end

local function span(color, text, small)
    return string.format('<span foreground="%s"%s>%s</span>', color, small and ' size="small"' or "", esc(text))
end
local function text(markup, args)
    return wibox.widget(gears.table.crush({ markup = markup, widget = wibox.widget.textbox }, args or {}))
end
local function line()
    return wibox.widget {
        { bg = C.idle, forced_height = math.max(1, dpi(1)), widget = wibox.container.background },
        top = dpi(4), bottom = dpi(4), widget = wibox.container.margin,
    }
end
local function short(path)
    return path:sub(1, #HOME) == HOME and "~" .. path:sub(#HOME + 1) or path
end
local function plan_name() return st.plan and st.plan ~= "" and " " .. st.plan:gsub("^%l", string.upper) or "" end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------
local function open_terminal(cmd, cwd)
    awful.spawn({ cfg.terminal, "--working-directory=" .. (cwd or cfg.cwd), "-e", cmd })
end

local function jump(s)
    local name = s.name ~= "new session" and s.name or ""
    require("claude").jump_to { pid = s.pid, cwd = s.cwd, name = name, title = name }
end

local ask = askpopup.new {
    name = "codex", title = "ChatGPT", key = "chatgpt",
    C = C, cfg = cfg,
    icon = function() return MARK.brand end,
    default_model = function() return st.default_model end,
    model_label = function(m) return m:gsub("^gpt%-", ""):gsub("%-", " ") end,
    terminal = function(sid) open_terminal(sid and "codex resume " .. sid or "codex") end,
    tools_on = "Web: on", tools_off = "Web: off",
    tools_tip = "Let quick-ask search the web",
    efforts = { "low", "medium", "high" }, effort = cfg.effort,
    efforts_tip = "How long it thinks: higher is better on hard questions, slower, and uses more of the plan limit",
    on_open = function() if panel then panel.visible = false end end,
    on_done = function() refresh("full") end,
    command = function(chat, prompt, images)
        local args = { "codex", "exec", "--json", "--skip-git-repo-check", "-s", "read-only",
            "-c", string.format('web_search="%s"', chat.use_tools and "live" or "disabled"),
            "-c", string.format('model_reasoning_effort="%s"', chat.effort),
            "-c", 'developer_instructions="You are a quick desktop assistant opened from a status bar. '
                .. "Be concise; prefer short answers and short code snippets. The user runs Arch Linux "
                .. 'with the somewm (AwesomeWM-on-Wayland) compositor."' }
        local model = cfg.models[chat.model_i]
        if model and model ~= "default" then gears.table.merge(args, { "-m", model }) end
        if chat.sid then gears.table.merge(args, { "resume", chat.sid }) end
        for _, f in ipairs(images or {}) do gears.table.merge(args, { "-i", f }) end   -- after `resume`: its own -i
        gears.table.merge(args, { "--", prompt })
        return args, [[
if .type == "thread.started" then "S " + .thread_id
elif .type == "item.completed" and .item.type == "agent_message" then "P " + (.item.text | gsub("\n"; "\u001f"))
elif .type == "item.started" and .item.type == "command_execution" then "T a command"
elif .type == "item.started" and .item.type == "web_search" then "T web search"
elif .type == "error" then "I " + (.message // "error" | split("\n")[0])
elif .type == "turn.completed" then "R success false "
elif .type == "turn.failed" then "R error true " + (.error.message // "failed" | gsub("\n"; "\u001f"))
else empty end]]
    end,
}
M.ask = ask.ask

-- Continue a session in the other assistant: the helper copies the conversation
-- over (the original stays as it is), then the copy opens in its folder.
local handing = false
local function hand_over(mode, id, resume)
    if handing or not id then return end
    handing = true
    awful.spawn.easy_async({ "python3", "-I", HELPER, mode, id }, function(out, err)
        handing = false
        local new, cwd = out:match("^OK\t([%x%-]+)\t([^\n]+)")
        if new then
            open_terminal(resume .. new, gears.filesystem.dir_readable(cwd) and cwd or nil)
            refresh("list")
            return
        end
        require("naughty").notification { title = "Could not hand the session over",
            message = esc(out:match("^E\t([^\n]+)") or err ~= "" and err:sub(-300) or "no answer from Codex") }
    end)
end
function M.from_claude(sid)
    if st.account == "out" or st.account == "missing" then return M.toggle() end   -- sign in / install first
    hand_over("import", sid, "codex resume ")
end
function M.to_claude(id) hand_over("export", id, "claude --resume ") end

-- Closed sessions picker (the helper leaves running ones and quick asks out)
local history
function M.toggle_history()
    ask.hide()
    if st.account == "missing" then M.toggle_panel() return end
    if panel then panel.visible = false end
    history = history or require("sessionhistory").new {
        title = "ChatGPT", terminal = cfg.terminal, helper = { "python3", "-I", HELPER, "history" },
        command = function(id) return "codex resume " .. id end,
        other = "Claude", hand_over = function(id) M.to_claude(id) end,
    }
    history.toggle()
end

-- Not usable yet: start the sign-in, or say what is missing
function M.toggle(s)
    if st.account == "out" then open_terminal("codex login"); full_at = 0 return end
    if st.account == "missing" then M.toggle_panel() return end
    ask.toggle(s)
end

---------------------------------------------------------------------------
-- Panel
---------------------------------------------------------------------------
local pencils = {}
local function pencil(color)
    pencils[color] = pencils[color] or gears.color.recolor_image(gears.surface.load_uncached(
        gears.filesystem.get_configuration_dir() .. "icons/pencil.svg"), color)
    return pencils[color]
end

local renaming, keep_open = nil, false   -- { id, box } while editing; Esc just ended an edit
local function stop_rename()
    if not renaming then return end
    renaming = nil
    awful.keygrabber.stop()
end
local panel_content
local function start_rename(s)
    stop_rename()
    local this = { id = s.id, box = wibox.widget.textbox() }
    renaming = this
    panel.widget = panel_content()
    awful.prompt.run {
        textbox = this.box, text = s.name, bg_cursor = C.accent,
        exe_callback = function(name)
            name = name:gsub("%c", " "):match("^%s*(.-)%s*$")
            if name == "" or name == s.name then return end
            s.name = name
            awful.spawn.easy_async({ "python3", "-I", HELPER, "rename", s.id, name }, function() refresh("list") end)
        end,
        keypressed_callback = function(_, key)
            if key ~= "Escape" then return end
            keep_open = true
            gears.timer.start_new(0.2, function() keep_open = false; return false end)
        end,
        done_callback = function()
            if renaming == this then renaming = nil end
            if panel.visible then panel_render() end
        end,
    }
end
-- clicking a window ends the edit, otherwise typing would still land in it
client.connect_signal("button::press", function() if renaming then panel.visible = false end end)

local tip = awful.tooltip { text = "Continue a copy in Claude" }   -- on ⇄

-- dot: state colour; on_click; resume command copied by right click
local function row(s, dot, meta, meta_color, on_click)
    local editing = renaming and renaming.id == s.id
    local body = wibox.widget {
        {
            {
                text(span(dot, "●"), { forced_width = dpi(16) }),
                editing and renaming.box or text(span(C.fg, s.name), { ellipsize = "end" }),
                not editing and text(span(meta_color, meta, true)) or nil,
                spacing = dpi(8), layout = wibox.layout.align.horizontal,
            },
            text(span(C.idle, editing and "Enter = save · Esc = cancel" or short(s.cwd), true)),
            spacing = dpi(1), layout = wibox.layout.fixed.vertical,
        },
        left = dpi(10), right = dpi(4), top = dpi(5), bottom = dpi(5), widget = wibox.container.margin,
    }
    local pen
    if s.id and not editing then
        local icon = wibox.widget { image = pencil(C.idle), forced_width = dpi(14), forced_height = dpi(14),
            widget = wibox.widget.imagebox }
        pen = wibox.widget {
            { icon, valign = "center", widget = wibox.container.place },
            left = dpi(6), right = dpi(10), widget = wibox.container.margin,
        }
        pen:connect_signal("mouse::enter", function() icon.image = pencil(C.accent) end)
        pen:connect_signal("mouse::leave", function() icon.image = pencil(C.idle) end)
        pen:buttons { awful.button({}, 1, function() start_rename(s) end) }
        local swap = wibox.widget { markup = string.format('<span foreground="%s">⇄</span>', C.idle),
            widget = wibox.widget.textbox }
        local swap_box = wibox.widget { swap, left = dpi(8), right = dpi(2), widget = wibox.container.margin }
        swap_box:connect_signal("mouse::enter", function() swap.markup = string.format('<span foreground="%s">⇄</span>', C.accent) end)
        swap_box:connect_signal("mouse::leave", function() swap.markup = string.format('<span foreground="%s">⇄</span>', C.idle) end)
        swap_box:buttons { awful.button({}, 1, function() panel.visible = false; M.to_claude(s.id) end) }
        tip:add_to_object(swap_box)
        pen = wibox.widget { swap_box, pen, layout = wibox.layout.fixed.horizontal }
    end
    local w = wibox.widget {
        { nil, body, pen, layout = wibox.layout.align.horizontal },
        shape = function(cr, ww, h) gears.shape.rounded_rect(cr, ww, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    w:connect_signal("mouse::enter", function() w.bg = C.bg1 end)
    w:connect_signal("mouse::leave", function() w.bg = nil end)
    if not editing then
        body:buttons {
            awful.button({}, 1, function() panel.visible = false; on_click() end),
            awful.button({}, 3, function()
                panel.visible = false
                if s.id then awful.spawn({ "wl-copy", "--", "codex resume " .. s.id }) end
            end),
        }
    end
    return w
end

local function limit_row(l)
    local inner = cfg.panel_width - 2 * dpi(12)
    local color = l.used >= 75 and limit_color(l.used) or C.brand
    return wibox.widget {
        {
            text(span(C.fg, limit_name(l.mins))),
            nil,
            text(span(C.fg, l.used .. "% used") .. span(C.idle, "   " .. reset_text(l.reset), true)),
            layout = wibox.layout.align.horizontal,
        },
        {
            {
                { bg = color, forced_height = dpi(5), forced_width = math.max(dpi(2), inner * math.min(100, l.used) / 100),
                  widget = wibox.container.background },
                layout = wibox.layout.fixed.horizontal,
            },
            bg = C.bg1, forced_height = dpi(5), widget = wibox.container.background,
        },
        spacing = dpi(4), layout = wibox.layout.fixed.vertical,
    }
end

local ORDER = { wait = 1, busy = 2, idle = 3 }
panel_content = function()
    local list = wibox.widget { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    local function heading(s) list:add(wibox.widget { text(span(C.idle, s, true)), left = dpi(10), widget = wibox.container.margin }) end
    if #st.sessions > 0 then
        heading("Terminal · " .. #st.sessions)
        local l = gears.table.clone(st.sessions, false)
        table.sort(l, function(a, b)
            if a.state ~= b.state then return ORDER[a.state] < ORDER[b.state] end
            return a.pid < b.pid
        end)
        for _, s in ipairs(l) do
            local word, color = STATE[s.state][1], STATE[s.state][2]
            list:add(row(s, color, word .. (s.at and " · " .. ago(s.at) or ""), color, function() jump(s) end))
        end
        list:add(line())
    end
    if #st.recent > 0 then
        heading("Recent")
        for i = 1, math.min(cfg.recent, #st.recent) do
            local s = st.recent[i]
            list:add(row(s, C.bg1, ago(s.at), C.idle, function() open_terminal("codex resume " .. s.id, s.cwd) end))
        end
        list:add(line())
    end
    local limits = wibox.widget { spacing = dpi(8), layout = wibox.layout.fixed.vertical }
    for _, l in ipairs(st.limits) do limits:add(limit_row(l)) end
    if notice() then limits:add(text(span(C.idle, notice()))) end

    local function act(fn) return function() panel.visible = false; fn() end end
    local buttons = wibox.widget { spacing = dpi(6), layout = wibox.layout.fixed.horizontal }
    if st.account == "out" then
        buttons:add(button("Sign in", act(M.toggle), "Runs `codex login`, which opens your browser"))
    elseif st.account ~= "missing" then
        buttons:add(button("Quick ask", act(function() ask.toggle() end), "Mod4+g"))
        buttons:add(button("New", act(function() open_terminal("codex") end), "New session in a terminal"))
        buttons:add(button("Continue last", act(function() open_terminal("codex resume --last") end)))
        buttons:add(button("History", act(M.toggle_history), "Reopen any closed session (Mod4+Shift+g)"))
    end
    buttons:add(button("Website", act(function() awful.spawn({ "xdg-open", "https://chatgpt.com" }) end), "chatgpt.com"))
    return wibox.widget {
        {
            {
                {
                    { image = MARK.brand, forced_width = dpi(16), forced_height = dpi(16), valign = "center",
                      widget = wibox.widget.imagebox },
                    text("<b>ChatGPT" .. esc(plan_name()) .. "</b>"),
                    spacing = dpi(8), layout = wibox.layout.fixed.horizontal,
                },
                nil,
                text(span(C.idle, string.format("%d working · %d waiting", count("busy"), count("wait")), true),
                    { valign = "center" }),
                layout = wibox.layout.align.horizontal,
            },
            list, limits, buttons,
            spacing = dpi(10), layout = wibox.layout.fixed.vertical,
        },
        margins = dpi(12), widget = wibox.container.margin,
    }
end

panel_render = function()
    if panel and not renaming then panel.widget = panel_content() end   -- a redraw drops the text being typed
end

function M.toggle_panel()
    if not panel then
        panel = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            minimum_width = cfg.panel_width, maximum_width = cfg.panel_width,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = C.accent,
            shape = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        panel:connect_signal("mouse::leave", function() if not renaming then panel.visible = false end end)
        panel:connect_signal("property::visible", function() if not panel.visible then stop_rename() end end)
        require("escclose").register(panel, function() if not keep_open then panel.visible = false end end)
        ui.track(panel, "chatgpt")
    end
    if panel.visible then panel.visible = false return end
    ask.hide()
    refresh(os.time() - full_at > 30 and "full" or "list")
    local s = mouse.screen or awful.screen.focused()
    local wa, width = s.workarea, cfg.panel_width + 2 * (panel.border_width or 0)
    panel.screen = s
    panel_render()
    panel.x = math.max(wa.x + dpi(6), math.min(mouse.coords().x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    panel.y = wa.y + dpi(6)
    panel.visible = true
end

---------------------------------------------------------------------------
-- Bar widget
---------------------------------------------------------------------------
function M.widget()
    local icon  = wibox.widget { image = mark_image(), resize = true, widget = wibox.widget.imagebox }
    local badge = text("", { ellipsize = "none", visible = false })
    local limit = text("", { ellipsize = "none", visible = false })
    local icon_box = wibox.widget { icon, top = dpi(5), bottom = dpi(5), widget = wibox.container.margin }
    local w = wibox.widget {
        { icon_box, badge, limit, spacing = dpi(3), layout = wibox.layout.fixed.horizontal },
        left = dpi(4), right = dpi(4), widget = wibox.container.margin,
    }
    w.icon, w.badge, w.limit = icon, badge, limit
    widgets[w] = true
    icon_box:buttons { awful.button({}, 1, function() M.toggle() end) }
    badge:buttons { awful.button({}, 1, function()
        for _, s in ipairs(st.sessions) do if s.state == "wait" then return jump(s) end end
        M.toggle_panel()
    end) }
    limit:buttons { awful.button({}, 1, function() M.toggle_panel() end) }
    w:buttons {
        awful.button({}, 2, function() open_terminal("codex") end),
        awful.button({}, 3, function() M.toggle_panel() end),
    }
    local rows = wibox.widget { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    local tip = awful.tooltip {
        objects = { w },
        timer_function = function()
            rows:reset()
            rows:add(text(span(C.idle, "ChatGPT" .. plan_name(), true)))
            for _, s in ipairs(st.sessions) do
                local state = STATE[s.state]
                rows:add(text(span(state[2], "●") .. " " .. esc(s.name)
                    .. (s.state == "idle" and "" or "  " .. span(state[2], state[1]))))
            end
            if #st.sessions > 0 then rows:add(line()) end
            local l = {}
            for _, x in ipairs(st.limits) do
                l[#l + 1] = string.format("%s  %d%% used, %s", limit_name(x.mins), x.used, reset_text(x.reset))
            end
            l[#l + 1] = notice()
            return esc(table.concat(l, "\n"))
        end,
    }
    tip.marginbox.widget = wibox.widget { rows, tip.textbox, spacing = dpi(4), layout = wibox.layout.fixed.vertical }
    M._tip = tip
    render()
    return w
end

M._state, M._refresh, M._start_rename = st, refresh, start_rename
M._panel = function() return panel, renaming end
M._ask = ask

local tick = 0
local timer = gears.timer { timeout = cfg.poll, autostart = true, callback = function()
    tick = tick + 1
    -- signed out: look again often enough to notice a finished sign-in
    local every = (st.account == "out" or st.account == "missing") and 30 or cfg.full_every
    if os.time() - full_at >= every then refresh("full")
    elseif panel and panel.visible then refresh("list")
    elseif #st.sessions > 0 or tick % math.ceil(cfg.poll_idle / cfg.poll) == 0 then refresh("poll") end
end }
gears.timer.delayed_call(function() refresh("full") end)
-- signing in or out rewrites auth.json: show it right away
local auth_monitor
pcall(function()
    auth_monitor = lgi.Gio.File.new_for_path((os.getenv("CODEX_HOME") or HOME .. "/.codex") .. "/auth.json")
        :monitor_file(lgi.Gio.FileMonitorFlags.NONE)
    local pending = false
    auth_monitor.on_changed = function()
        if pending then return end
        pending = true
        gears.timer.start_new(1, function() pending = false; refresh("full"); return false end)
    end
end)
awesome.connect_signal("exit", function()
    timer:stop()
    if auth_monitor then pcall(function() auth_monitor:cancel() end) end
    if anim then anim:stop() end
end)
ui.on_accent(function(color)
    ask.set_border(color)
    if panel then panel.border_color = color end
end)

return M
