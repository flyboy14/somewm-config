-- Key repeat for awful.prompt (Alt+F2 run prompt etc.). somewm sends no key
-- repeats to keygrabbers, so holding Left/Right/BackSpace/a letter did one
-- step only. We wrap the grabber awful.prompt installs and synthesize
-- "press" events at the configured keyboard repeat delay/rate.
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
