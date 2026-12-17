-- askpopup.lua: quick-ask popup shared by the assistants in the bar
-- (claude.lua, chatgpt.lua): prompt, streamed answer, follow-ups, code block
-- copying, model pills, clipboard context.
--
--   local ask = require("askpopup").new {
--       name, title, key,           command name, heading, ui.track key
--       C, cfg,                     colours; width, max_clip, ask_cwd, models
--       icon(), default_model(), model_label(m),
--       command(chat, prompt)       -> argv, jq filter (see send())
--       terminal(sid)               continue in a terminal (sid may be nil)
--       tools_on, tools_off, tools_tip,
--       efforts, effort, efforts_tip,  optional: reasoning effort pills, first
--                                   choice; the pick is chat.effort
--       on_open(), on_done(),       optional
--   }
--   ask.toggle([screen]) · ask.ask(question, with_clip) · ask.hide()
--
-- Keys: Enter send · Esc stop (while streaming) / close · PgUp/PgDn scroll ·
-- Ctrl+1..9 copy code block n of the last answer · Alt+M next model ·
-- Alt+E next effort.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi
local lgi       = require("lgi")
local esc       = gears.string.xml_escape
local theme     = require("ui").C

local P = {}
local all = setmetatable({}, { __mode = "k" })   -- every popup made by new()

function P.button(label, fn, tip)
    local text = wibox.widget { markup = label, halign = "center", widget = wibox.widget.textbox }
    local w = wibox.widget {
        {
            text,
            left = dpi(8), right = dpi(8), top = dpi(2), bottom = dpi(2),
            widget = wibox.container.margin,
        },
        bg     = theme.bg1,
        shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    w.label = text
    w:buttons { awful.button({}, 1, fn) }
    if tip then awful.tooltip { objects = { w }, text = tip } end
    return w
end

local button = P.button

function P.new(o)
local M, C, cfg = {}, o.C, o.cfg

local chat = { turns = {}, sid = nil, running = false, use_clip = false, pid = nil,
               model_i = 1, use_tools = false, effort = o.effort,
               images = {} }   -- pasted image files waiting for the next question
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
                (t.clip and string.format(' <span foreground="%s" size="small">(+clipboard)</span>', C.idle) or "")
                .. (t.images and string.format(' <span foreground="%s" size="small">(+%d image%s)</span>',
                    C.idle, t.images, t.images > 1 and "s" or "") or ""))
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
    local n = #chat.images
    if n > 0 then
        set_status(string.format("📎 %d image%s attached · Backspace on an empty prompt removes the last",
            n, n > 1 and "s" or ""))
        return
    end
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
        -- children first: once the shell is gone they can no longer be found by it
        awful.spawn.easy_async({ "sh", "-c", 'pkill -TERM -P "$1"; kill -TERM "$1"', "sh", tostring(chat.pid) },
            function() end)
        chat.pid = nil
    end
    set_running(false)
end

local start_prompt   -- forward decl
local editor         -- lineedit handle of the open prompt
local cycle = {}     -- Alt+key in the prompt -> function(step)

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
    start_prompt()
end

-- awesome.restart() is an in-process reload: kill the streaming pipeline
-- synchronously so it doesn't outlive the Lua state that reads it.
awesome.connect_signal("exit", function()
    if chat.pid then
        os.execute("pkill -TERM -P " .. tonumber(chat.pid) .. "; kill -TERM " .. tonumber(chat.pid) .. " 2>/dev/null")
    end
end)

local function send(question, clip)
    local prompt_text = question
    if clip and clip ~= "" then
        prompt_text = "Context (from my clipboard):\n```\n" .. clip .. "\n```\n\n" .. question
    end
    chat.skip = 0
    line_h, line_h_n = {}, 0
    chat.gen = (chat.gen or 0) + 1
    local gen = chat.gen
    local images = chat.images
    chat.images = {}
    table.insert(chat.turns, { role = "user", text = question, clip = clip and clip ~= "",
                               images = #images > 0 and #images or nil })
    local answer = { role = "assistant", text = "" }
    table.insert(chat.turns, answer)
    update_transcript()
    set_status("thinking…")
    set_running(true)

    -- jq flattens the event stream into one line per event; newlines in text
    -- become \x1f and are restored here.
    --   S session id · D text · P text as a new paragraph · T tool name
    --   I status · R subtype is_error text · E anything that is not JSON
    -- input: optional argv whose stdout becomes the command's stdin
    local args, jq, input = o.command(chat, prompt_text, images)
    local function sh_join(list)
        local quoted = {}
        for i, a in ipairs(list) do quoted[i] = "'" .. a:gsub("'", "'\\''") .. "'" end
        return table.concat(quoted, " ")
    end
    local cmd = "cd '" .. cfg.ask_cwd:gsub("'", "'\\''") .. "' && "
        .. (input and sh_join(input) .. " | " .. sh_join(args) or sh_join(args) .. " </dev/null")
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
            elseif kind == "P" then
                answer.after_tool = nil
                answer.text = (answer.text ~= "" and answer.text .. "\n\n" or "") .. rest:gsub("\31", "\n")
                update_transcript()
            elseif kind == "I" then
                set_status(rest)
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
                answer.text = answer.err_lines or o.name .. " exited without an answer"
            end
            update_transcript()
            idle_status()
            if o.on_done then o.on_done() end
            if popup and popup.visible then start_prompt() end
        end,
    })
end

local function submit(q)
    if not q or q:match("^%s*$") then return end
    chat.draft = nil
    if chat.use_clip then
        awful.spawn.easy_async({ "wl-paste", "-n", "-t", "text" }, function(out)
            send(q, out:sub(1, cfg.max_clip))
        end)
    else
        send(q)
    end
end

-- Ctrl+V: awful.prompt only pastes the X primary selection (Shift+Insert),
-- so read the Wayland clipboard (async: wl-paste talks to this compositor)
-- and restart the prompt with the text appended.
-- Clipboard with text in it pastes the text; one with only an image (a
-- screenshot, "Copy image" in a browser) attaches it to the next question.
local IMG_DIR = gears.filesystem.get_cache_dir() .. "quickask/"
local IMG_TYPES = { ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/webp"] = "webp", ["image/gif"] = "gif" }

local function paste_text()
    awful.spawn.easy_async({ "wl-paste", "-n", "-t", "text" }, function(out)
        if not (popup and popup.visible) or out == "" then return end
        -- a copied line often ends in a newline: don't start a blank second line
        if editor and editor.active then editor:insert((out:sub(1, cfg.max_clip):gsub("[\r\n]+$", ""))) end
    end)
end

local function paste_image(mime)
    local file = string.format("%s%s-%d-%d.%s", IMG_DIR, o.key or "ask", os.time(), #chat.images + 1, IMG_TYPES[mime])
    -- drop images older than a day (sent ones are only needed while the CLI starts)
    local script = 'mkdir -p "$1" && find "$1" -type f -mmin +1440 -delete; wl-paste -t "$2" > "$3" && [ -s "$3" ]'
    awful.spawn.easy_async({ "sh", "-c", script, "sh", IMG_DIR, mime, file }, function(_, _, _, code)
        if code ~= 0 then set_status("could not read the image from the clipboard") return end
        table.insert(chat.images, file)
        if not chat.running then idle_status() end
    end)
end

local function paste()
    awful.spawn.easy_async({ "wl-paste", "--list-types" }, function(out)
        if not (popup and popup.visible) then return end
        local has_text, image = false, nil
        for t in out:gmatch("[^\n]+") do
            if t:match("^text/plain") or t == "UTF8_STRING" or t == "STRING" then has_text = true end
            if IMG_TYPES[t] and not image then image = t end
        end
        if image and not has_text then paste_image(image) else paste_text() end
    end)
end


start_prompt = function()
    if not (popup and popup.visible) then return end
    if editor then editor:stop() end
    editor = require("lineedit").run {
        prompt       = string.format('<span foreground="%s">❯ </span>', C.accent),
        textbox      = prompt_box,
        text         = chat.draft,   -- unsent text survives close/reopen
        cursor_color = C.accent,
        on_submit    = submit,
        on_change    = function(t) chat.draft = t end,
        on_cancel    = function() if popup then popup.visible = false end end,
        on_key = function(mod, key, text)
            local ctrl, alt, shift = mod.Control, mod.Mod1, mod.Shift
            local latin = require("kbfix").latin(key):lower()
            local step = alt and cycle[latin]
            if step then step(shift and -1 or 1); return true end
            if (ctrl and latin == "v" and not alt) or (shift and key == "Insert") then
                paste(); return true
            end
            if (key == "Return" or key == "KP_Enter") and not shift and text:match("^%s*$") then
                return true   -- nothing to send
            end
            if key == "BackSpace" and text == "" and #chat.images > 0 then
                table.remove(chat.images)
                idle_status(); return true
            end
            if key == "Prior" then
                scroll(chat.page or 10); return true
            elseif key == "Next" then
                scroll(-(chat.page or 10)); return true
            elseif ctrl and key:match("^[1-9]$") then
                copy_block(tonumber(key)); return true
            end
        end,
    }
end

-- Rows of pills, the active one framed. Click picks, scrolling steps, and
-- Alt+<key> / Alt+Shift+<key> in the prompt cycles.
local function pill_row(title, key, tip, items, label, get, set)
    local row = wibox.widget { spacing = dpi(4), layout = wibox.layout.fixed.horizontal }
    row:add(wibox.widget { markup = string.format('<span foreground="%s">%s</span>', C.idle, title),
        valign = "center", forced_width = dpi(50), widget = wibox.widget.textbox })
    local pills = {}
    local function paint()
        for i, w in ipairs(pills) do
            local on = i == get()
            -- active = thin accent frame on the normal pill (full accent fill was too bright)
            w.bg = C.bg1
            w.border_width = on and dpi(1) or 0
            w.border_color = C.accent
            w.label:set_markup(string.format('<span foreground="%s">%s</span>',
                on and C.fg or C.idle, esc(label(items[i]))))
        end
    end
    local function pick(i) set((i - 1) % #items + 1); paint() end
    for i in ipairs(items) do
        pills[i] = button("", function() pick(i) end)
        row:add(pills[i])
    end
    paint()
    row:buttons {
        awful.button({}, 4, function() pick(get() - 1) end),
        awful.button({}, 5, function() pick(get() + 1) end),
    }
    awful.tooltip { objects = { row }, text = string.format("%s\nAlt+%s / Alt+Shift+%s", tip, key, key) }
    cycle[key:lower()] = function(step) pick(get() + step) end
    return row
end

local function model_switch()
    return pill_row("Model", "M", "Model for the next question (the conversation carries over)", cfg.models,
        function(m)
            if m ~= "default" then return o.model_label(m) end
            local d = o.default_model()
            return "Default" .. (d and " (" .. d .. ")" or "")
        end,
        function() return chat.model_i end, function(i) chat.model_i = i end)
end

local function effort_switch()
    return pill_row("Effort", "E", o.efforts_tip, o.efforts,
        function(e) return (e:gsub("^%l", string.upper)) end,
        function() return gears.table.hasitem(o.efforts, chat.effort) or 1 end,
        function(i) chat.effort = o.efforts[i] end)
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
            { image = o.icon(), forced_width = dpi(16), forced_height = dpi(16),
              valign = "center", widget = wibox.widget.imagebox },
            { markup = "<b>" .. o.title .. "</b>", widget = wibox.widget.textbox },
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
                o.terminal(chat.sid)
                if popup then popup.visible = false end
            end, "Continue this conversation in a terminal"),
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
    tools_btn = button(chat.use_tools and o.tools_on or o.tools_off, function()
        chat.use_tools = not chat.use_tools
        tools_btn.label:set_markup(chat.use_tools and o.tools_on or o.tools_off)
    end, o.tools_tip)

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
            {
                model_switch(),
                o.efforts and effort_switch() or nil,
                spacing = dpi(6),
                layout  = wibox.layout.fixed.vertical,
            },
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
    for other in pairs(all) do if other ~= M then other.hide() end end   -- one prompt at a time
    if o.on_open then o.on_open() end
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
        require("ui").track(popup, o.key)
        -- no prompt is open while an answer streams: the first Esc stops it
        require("escclose").register(popup, function()
            if chat.running then stop_answer() else popup.visible = false end
        end)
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

M.hide = function() if popup then popup.visible = false end end
M.set_border = function(color) if popup then popup.border_color = color end end
M._scroll = function(n) scroll(n) end
M._chat = chat   -- test hook
M._editor = function() return editor end   -- test hook
all[M] = true
return M
end

P._all = all   -- test hook
return P
