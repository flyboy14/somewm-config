-- No auto-lock / screen-off during a call, whatever the app (Google Meet,
-- Viber, Telegram, Slack, Zoom, ...): locking is held while sharedetect.lua
-- reports a live microphone, camera or screen share.
--
-- Muting yourself can make an app close the microphone in mid-call. So the
-- playback streams the recording app had open meanwhile (the other side's
-- voice) are remembered, and the hold lasts until those are gone or paused.
--   require("callawake").setup()   -- after sharedetect and screensaver
--   require("callawake").active()  -- for debugging
local awful = require("awful")
local gears = require("gears")
local sd    = require("sharedetect")
local ss    = require("screensaver")

local M = {}

local held    = false
local streams = {}   -- playback stream index -> true, seen while the mic was live
local timer

-- "index pid" of every playing (not paused) playback stream
local PLAY_CMD = [[pactl -f json list sink-inputs 2>/dev/null | jq -r '
  .[] | select(.corked | not)
  | "\(.index) \(.properties["application.process.id"] // 0)"' 2>/dev/null]]

local function set(on)
    if on ~= held then
        held = on
        ss.hold("call", on)
    end
    if on then
        if not timer.started then timer:start() end
    else
        streams = {}
        if timer.started then timer:stop() end
    end
end

function M.check()
    if sd.mic or sd.camera or sd.sharing then set(true) end
    if not held then return end
    awful.spawn.easy_async_with_shell(PLAY_CMD, function(out)
        local rec, now = {}, {}
        if sd.mic then for _, p in ipairs(sd.mic_pids or {}) do rec[p] = true end end
        for idx, pid in out:gmatch("(%d+) (%d+)") do
            pid = tonumber(pid)
            if streams[idx] or (pid > 0 and rec[pid]) then now[idx] = true end
        end
        streams = now
        set(sd.mic or sd.camera or sd.sharing or next(streams) ~= nil)
    end)
end

function M.active() return held end

local started = false
function M.setup()
    if started then return end
    started = true
    timer = gears.timer { timeout = 10, callback = M.check }   -- runs only during a call
    for _, sig in ipairs { "changed", "camera", "mic" } do
        awesome.connect_signal("sharedetect::" .. sig, M.check)
    end
    M.check()
end

return M
