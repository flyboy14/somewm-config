-- GPU load for the bar metrics, and a watch for the two things that make the
-- whole desktop stutter while CPU and RAM look fine (every app shares the GPU
-- with the compositor, so the cursor lags too):
--   * GPU saturated for a while  -> who uses it: notification + log
--   * GPU hang (kernel reset it) -> which app: notification + log
-- Log: ~/.cache/somewm/gpu.log
--   require("gpuwatch").setup()
--   require("gpuwatch").sample()   -- busy %, nil without an xe GPU; every 2s
-- Load = time the GPU was not in its idle state (xe gtidle counter): one small
-- sysfs read. The per-app scan (gpu-top.py) runs only while it is saturated.
local awful   = require("awful")
local gears   = require("gears")
local naughty = require("naughty")
local GLib    = require("lgi").GLib

local M = { busy = nil }

local cfg = {
    high    = 90,    -- % that counts as saturated
    after   = 20,    -- seconds of it before looking for the app
    relog   = 60,    -- log again this often while it lasts
    renotify = 600,  -- at most one saturation notification per this many seconds
}

local LOG = gears.filesystem.get_cache_dir() .. "gpu.log"
local TOP = gears.filesystem.get_configuration_dir() .. "gpu-top.py"

local idle_file
for card = 0, 3 do
    local p = "/sys/class/drm/card" .. card .. "/device/tile0/gt0/gtidle/idle_residency_ms"
    local f = io.open(p, "r")
    if f then f:close(); idle_file = p; break end
end

local function log(text)
    local f = io.open(LOG, "a")
    if not f then return end
    f:write(os.date("%F %T "), text, "\n")
    f:close()
end

local function now() return GLib.get_monotonic_time() / 1e6 end

local high_since, last_log, last_note
local function saturated()
    local t = now()
    last_log = t
    awful.spawn.easy_async({ "python3", TOP }, function(out)
        local who = {}
        for pct, _, name in out:gmatch("(%d+) (%d+) ([^\n]+)") do who[#who + 1] = name .. " " .. pct .. "%" end
        local text = #who > 0 and table.concat(who, ", ") or "no app found"
        log(string.format("busy %d%%: %s", M.busy or 0, text))
        if not last_note or t - last_note >= cfg.renotify then
            last_note = t
            naughty.notification { title = "GPU overloaded", timeout = 15,
                text = gears.string.xml_escape(text) .. "\nThe desktop may stutter until it calms down." }
        end
    end)
end

local last_idle, last_t
function M.sample()
    if not idle_file then return nil end
    local f = io.open(idle_file, "r")
    if not f then return M.busy end
    local idle = tonumber(f:read("*l"))
    f:close()
    local t = now()
    if idle and last_idle and t > last_t then
        M.busy = math.max(0, math.min(100, 100 - (idle - last_idle) / (t - last_t) / 10))
    end
    last_idle, last_t = idle, t
    if (M.busy or 0) >= cfg.high then
        high_since = high_since or t
        if t - high_since >= cfg.after and (not last_log or t - last_log >= cfg.relog) then saturated() end
    else
        high_since = nil
    end
    return M.busy
end

-- "... Timedout job: ... in firefox [291207]"
function M._kernel_line(line)
    local app, pid = line:match("Timedout job:.* in (.-) %[(%d+)%]")
    if not app then return end
    log("HANG in " .. app .. " [" .. pid .. "]")
    naughty.notification { title = "GPU hang: " .. gears.string.xml_escape(app), timeout = 0,
        text = "The kernel reset the GPU. If things lag from now on, restart this app." }
end

local started = false
function M.setup()
    if started or not idle_file then return end
    started = true
    local pid, dying
    local function watch()
        if dying then return end
        pid = awful.spawn.with_line_callback(
            { "journalctl", "-k", "-f", "-n", "0", "-o", "cat", "-g", "Timedout job" }, {
            stdout = M._kernel_line,
            exit = function()
                pid = nil
                if not dying then gears.timer.start_new(30, function() watch(); return false end) end
            end,
        })
        if type(pid) ~= "number" then pid = nil end
    end
    watch()
    awesome.connect_signal("exit", function()   -- hot reload: don't leak the follower
        dying = true
        if pid then awesome.kill(pid, 15) end
    end)
end

return M
