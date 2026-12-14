-- Hide the bottom taskbar when the current workspace has at most one window
-- (nothing to switch between). It stays visible when that single window is
-- minimized, so it can still be restored from its tab. Hiding the wibar frees
-- its strut, so the window grows into the space.
--   require("taskbarhide").attach(s, s.mytaskbar)
local gears = require("gears")
local awful = require("awful")

local M = {}

local bars = setmetatable({}, { __mode = "k" })   -- wibar -> screen

-- tasks the bottom tasklist would show (same set as filter.currenttags)
local function tasks(s)
    local list = {}
    for _, c in ipairs(client.get(s)) do
        if c.valid and not c.skip_taskbar
            and awful.widget.tasklist.filter.currenttags(c, s) then
            list[#list + 1] = c
        end
    end
    return list
end

local function update()
    for bar, s in pairs(bars) do
        if bar.valid and s.valid then
            local list = tasks(s)
            local show = #list > 1 or (#list == 1 and list[1].minimized)
            if bar.visible ~= show then bar.visible = show end
        end
    end
end

local pending = false
local function schedule()
    if pending then return end
    pending = true
    gears.timer.delayed_call(function() pending = false; update() end)
end

local connected = false
local function connect()
    if connected then return end
    connected = true
    for _, sig in ipairs { "request::manage", "request::unmanage", "tagged", "untagged",
                           "property::minimized", "property::skip_taskbar",
                           "property::screen", "property::sticky" } do
        client.connect_signal(sig, schedule)
    end
    tag.connect_signal("property::selected", schedule)
end

function M.attach(s, bar)
    connect()
    bars[bar] = s
    schedule()
end

M.update = schedule
return M
