-- Key repeat for awful.prompt (Alt+F2 run prompt etc.). somewm sends no key
-- repeats to keygrabbers, so holding Left/Right/BackSpace/a letter did one
-- step only. We wrap the grabber awful.prompt installs and synthesize
-- "press" events at the configured keyboard repeat delay/rate.
-- Also adds Ctrl+V to those prompts, see paste() below.
-- (clipboard.lua's picker has its own repeat and is not touched.)
local gears = require("gears")
local awful = require("awful")
local kg = require("awful.keygrabber")

local M = {}

local NO_REPEAT = {
    Return = true, KP_Enter = true, Escape = true, Tab = true, ISO_Left_Tab = true,
    Shift_L = true, Shift_R = true, Control_L = true, Control_R = true,
    Alt_L = true, Alt_R = true, Super_L = true, Super_R = true, Meta_L = true,
    Meta_R = true, ISO_Level3_Shift = true, Caps_Lock = true, Num_Lock = true,
    ISO_Next_Group = true,
}

-- Ctrl+V: paste the CLIPBOARD at the cursor, by "typing" it into the prompt.
-- Not an awful.prompt hook: somewm reports Ctrl as two modifiers ("Control"
-- and "Ctrl"), so a { "Control" } hook never matches, and a hook that returns
-- text runs the command at once even when told to keep the prompt open.
-- Reads the newest cliphist entry (fed by clipboard.lua's wl-paste watchers):
-- a synchronous wl-paste inside the compositor deadlocks until popen's 3s
-- timeout. Newlines / control characters become spaces.
local MAX_PASTE = 4096   -- bytes
function M.read_clip()
    local f = io.popen("cliphist list 2>/dev/null | head -n1 | grep -vF '[[ binary data' | cliphist decode 2>/dev/null")
    if not f then return "" end
    local s = f:read("*a") or ""
    f:close()
    return s
end

local function is_paste(mods, key)
    local ctrl = false
    for _, m in ipairs(mods) do
        if m == "Control" then ctrl = true
        elseif m == "Shift" or m == "Mod1" or m == "Mod4" then return false end
    end
    return ctrl and require("kbfix").latin(key):lower() == "v"
end

local function paste(g)
    local s = require("lineedit")._clean((M.read_clip():sub(1, MAX_PASTE):gsub("%c+", " ")))
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do g({}, ch, "press") end
end

local wrapped_of = setmetatable({}, { __mode = "k" })   -- wrapper -> state

local function cancel(st)
    if st.timer then st.timer:stop(); st.timer = nil end
    st.key = nil
end

local function wrap(g)
    local st = {}
    local function w(mod, key, event)
        if event == "press" then
            cancel(st)
            if is_paste(mod, key) then return paste(g) end
            local r = g(mod, key, event)
            if not NO_REPEAT[key] then
                st.key = key
                local delay = (awful.input.keyboard_repeat_delay or 500) / 1000
                local rate = awful.input.keyboard_repeat_rate or 25
                st.timer = gears.timer.start_new(delay, function()
                    if st.key ~= key then return false end
                    st.timer = gears.timer.start_new(1 / rate, function()
                        if st.key ~= key then return false end
                        g(mod, key, "press")
                        return st.key == key
                    end)
                    return false
                end)
            end
            return r
        else
            if not NO_REPEAT[key] then cancel(st) end
            return g(mod, key, event)
        end
    end
    wrapped_of[w] = st
    return w
end

function M.setup()
    if kg._repeat_wrapped then return end
    kg._repeat_wrapped = true
    local run, stop = kg.run, kg.stop
    kg.run = function(g, ...)
        local info = debug.getinfo(2, "S")
        if type(g) == "function" and info and info.short_src:find("awful/prompt", 1, true) then
            g = wrap(g)
            M._last = g
        end
        return run(g, ...)
    end
    kg.stop = function(g, ...)
        local st = g and wrapped_of[g]
        if st then cancel(st) end
        return stop(g, ...)
    end
end

return M
