-- Minimal UTF-8-safe single-prompt line editor (replaces awful.prompt in the
-- quick-ask popups). awful.prompt moves the cursor by bytes and assumes every
-- non-ASCII character is 2 bytes, so 3-byte characters (™, €, —, emoji) get
-- split: Backspace leaves broken UTF-8 and the markup flickers.
--
-- local ed = lineedit.run {
--     textbox, prompt (markup), cursor_color, text (initial),
--     on_submit(text), on_cancel(text), on_change(text),
--     on_key(mod_set, key, text) -> true when handled,
-- }
-- ed:insert(str) · ed:get() · ed:stop() · ed.active
--
-- Keys: Enter submit · Shift+Enter newline · Esc / Ctrl+C / Ctrl+G cancel ·
-- Left, Right, Home, End · Ctrl+Left/Right words · Backspace/Delete ·
-- Ctrl+Backspace/Ctrl+W word back · Ctrl+Delete word forward ·
-- Ctrl+A/E/B/F/D/H/K/U (readline).
local awful = require("awful")
local gstring = require("gears.string")

local M = {}

local function is_cont(s, i)          -- UTF-8 continuation byte
    local b = s:byte(i)
    return b and b >= 0x80 and b < 0xC0
end

local function prev(s, i)             -- start of the character before byte i
    if i <= 1 then return 1 end
    i = i - 1
    while i > 1 and is_cont(s, i) do i = i - 1 end
    return i
end

local function nxt(s, i)              -- start of the character after byte i
    if i > #s then return #s + 1 end
    i = i + 1
    while i <= #s and is_cont(s, i) do i = i + 1 end
    return i
end

local function nchars(s)
    local n = 0
    for _ in s:gmatch("[^\128-\191]") do n = n + 1 end
    return n
end

local function is_word(s, i)
    local c = s:sub(i, nxt(s, i) - 1)
    return not c:match("^[%s%p]$")
end

local function word_left(s, i)
    while i > 1 and not is_word(s, prev(s, i)) do i = prev(s, i) end
    while i > 1 and is_word(s, prev(s, i)) do i = prev(s, i) end
    return i
end

local function word_right(s, i)
    while i <= #s and not is_word(s, i) do i = nxt(s, i) end
    while i <= #s and is_word(s, i) do i = nxt(s, i) end
    return i
end

-- Drop anything that isn't valid UTF-8, so pasted junk can't break markup.
local function clean(s)
    local out, i = {}, 1
    while i <= #s do
        local b = s:byte(i)
        local n = b < 0x80 and 1 or b >= 0xF0 and b < 0xF5 and 4 or b >= 0xE0 and 3 or b >= 0xC2 and b < 0xE0 and 2 or 0
        local ok = n > 0
        for k = 1, n - 1 do ok = ok and is_cont(s, i + k) end
        if ok then out[#out + 1] = s:sub(i, i + n - 1); i = i + n else i = i + 1 end
    end
    return (table.concat(out):gsub("\r\n?", "\n"))
end

function M.run(args)
    local ed = { active = true }
    local text = clean(args.text or "")
    local pos = #text + 1
    local grabber

    local function render()
        local before, cur, after = text:sub(1, pos - 1), text:sub(pos, nxt(text, pos) - 1), text:sub(nxt(text, pos))
        local nl = ""
        if cur == "" then cur = " " elseif cur == "\n" then cur, nl = " ", "\n" end
        args.textbox:set_markup((args.prompt or "") .. gstring.xml_escape(before)
            .. string.format('<span background="%s">%s</span>', args.cursor_color or "#ffffff", gstring.xml_escape(cur))
            .. nl .. gstring.xml_escape(after))
    end

    local function changed()
        render()
        if args.on_change then args.on_change(text) end
    end

    local function cut(a, b)          -- remove bytes [a, b)
        text = text:sub(1, a - 1) .. text:sub(b)
        pos = a
    end

    function ed:get() return text end

    function ed:insert(s)
        s = clean(s)
        if s == "" or not ed.active then return end
        text = text:sub(1, pos - 1) .. s .. text:sub(pos)
        pos = pos + #s
        changed()
    end

    function ed:stop()
        if not ed.active then return end
        ed.active = false
        awful.keygrabber.stop(grabber)
    end

    local function finish(cb)
        ed:stop()
        args.textbox:set_markup("")
        if cb then cb(text) end
    end

    local latin = require("kbfix").latin
    grabber = awful.keygrabber.run(function(mods, key, event)
        if event ~= "press" then return end
        local mod = {}
        for _, m in ipairs(mods) do mod[m] = true end
        if args.on_key and args.on_key(mod, key, text) then return end
        if not ed.active then return end   -- on_key may have stopped us

        local ctrl, k = mod.Control, latin(key)
        if key == "Escape" or (ctrl and (k == "c" or k == "g")) then
            finish(args.on_cancel); return
        elseif key == "Return" or key == "KP_Enter" then
            if mod.Shift then ed:insert("\n") else finish(args.on_submit) end
            return
        end

        local old_text, old_pos = text, pos
        if key == "BackSpace" or (ctrl and k == "h") then
            if ctrl and key == "BackSpace" then cut(word_left(text, pos), pos)
            elseif pos > 1 then cut(prev(text, pos), pos) end
        elseif ctrl and k == "w" then
            cut(word_left(text, pos), pos)
        elseif key == "Delete" or key == "KP_Delete" or (ctrl and k == "d") then
            if ctrl and key ~= "d" and k ~= "d" then cut(pos, word_right(text, pos))
            elseif pos <= #text then cut(pos, nxt(text, pos)) end
        elseif key == "Left" or (ctrl and k == "b") then
            pos = (ctrl and key == "Left") and word_left(text, pos) or prev(text, pos)
        elseif key == "Right" or (ctrl and k == "f") then
            pos = (ctrl and key == "Right") and word_right(text, pos) or nxt(text, pos)
        elseif key == "Home" or (ctrl and k == "a") then
            pos = 1
        elseif key == "End" or (ctrl and k == "e") then
            pos = #text + 1
        elseif ctrl and k == "k" then
            cut(pos, #text + 1)
        elseif ctrl and k == "u" then
            text, pos = text:sub(pos), 1
        elseif not ctrl and not mod.Mod1 and not mod.Mod4 and nchars(key) == 1 then
            ed:insert(key); return
        end
        if text ~= old_text then changed() elseif pos ~= old_pos then render() end
    end)
    render()
    return ed
end

M._clean = clean   -- test hooks
M._prev, M._nxt = prev, nxt
return M
