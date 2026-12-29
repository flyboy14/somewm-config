-- GPU load for the bar metrics, and a watch for the two things that make the
-- whole desktop stutter while CPU and RAM look fine (every app shares the GPU
-- with the compositor, so the cursor lags too):
--   * GPU saturated for a while  -> who uses it: notification + log, with a
--     Kill button per heavy app (never the compositor)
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
    kill_min = 10,   -- % of the GPU an app must use to get a Kill button
    kill_max = 2,    -- buttons per notification, busiest first
    grace    = 5,    -- seconds between asking the app to quit and forcing it
}
-- killing these ends the session
local PROTECTED = { somewm = true, Xwayland = true, systemd = true }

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

-- Start time of a process: tells it from a later one that reuses its PID.
-- nil when it is gone or a zombie.
local function born(pid)
    local f = io.open("/proc/" .. pid .. "/stat", "r")
    if not f then return nil end
    local rest = (f:read("*a") or ""):match(".*%) (.*)")   -- the name may hold spaces
    f:close()
    if not rest or rest:match("^[ZX]") then return nil end
    local i = 0
    for v in rest:gmatch("%S+") do
        i = i + 1
        if i == 20 then return v end
    end
end

-- "RDD Process" -> "RDD Process (firefox)": helpers have cryptic names, so add
-- the app they belong to = the last ancestor before a shell or the session.
local OUTSIDE = { systemd = true, somewm = true, ["systemd-run"] = true, foot = true,
                  sh = true, bash = true, zsh = true, login = true }
function M._label(pid, name)
    local owner, cur = nil, pid
    for _ = 1, 10 do
        local f = io.open("/proc/" .. cur .. "/stat", "r")
        if not f then break end
        local s = f:read("*a") or ""
        f:close()
        local comm, ppid = s:match("%((.*)%) %S (%d+)")
        if not comm or OUTSIDE[comm] or comm:match("^tmux") then break end
        owner, cur = comm, ppid
    end
    return owner and owner ~= name and name .. " (" .. owner .. ")" or name
end

local function kill_app(app)
    if not app.born or born(app.pid) ~= app.born then return end
    log(string.format("KILL %s [%d] from the notification", app.name, app.pid))
    awesome.kill(app.pid, 15)
    gears.timer.start_new(cfg.grace, function()
        if born(app.pid) == app.born then
            log(string.format("KILL %s [%d] forced", app.name, app.pid))
            awesome.kill(app.pid, 9)
        end
        return false
    end)
end

-- apps: { { pct, pid, name, born }, ... } busiest first
function M._notify(apps, text)
    local actions, targets = {}, {}
    for _, a in ipairs(apps) do
        if #actions < cfg.kill_max and a.pct >= cfg.kill_min and a.born and not PROTECTED[a.name] then
            actions[#actions + 1] = naughty.action { name = "Kill " .. gears.string.xml_escape(M._label(a.pid, a.name)) }
            targets[#targets + 1] = a
        end
    end
    local n = naughty.notification { title = "GPU overloaded", timeout = #actions > 0 and 30 or 15,
        text = gears.string.xml_escape(text) .. "\nThe desktop may stutter until it calms down.",
        actions = actions }
    for i, act in ipairs(actions) do
        act:connect_signal("invoked", function() kill_app(targets[i]) end)
    end
    -- a click on the banner itself only closes it
    pcall(function() require("barwidgets").set_open_handler(n, function() end) end)
    return n
end

local high_since, last_log, last_note
function M._saturated()
    local t = now()
    last_log = t
    awful.spawn.easy_async({ "python3", TOP }, function(out)
        local who, apps = {}, {}
        for pct, pid, name in out:gmatch("(%d+) (%d+) ([^\n]+)") do
            who[#who + 1] = name .. " " .. pct .. "%"
            apps[#apps + 1] = { pct = tonumber(pct), pid = tonumber(pid), name = name, born = born(pid) }
        end
        local text = #who > 0 and table.concat(who, ", ") or "no app found"
        log(string.format("busy %d%%: %s", M.busy or 0, text))
        if not last_note or t - last_note >= cfg.renotify then
            last_note = t
            M._notify(apps, text)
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
        if t - high_since >= cfg.after and (not last_log or t - last_log >= cfg.relog) then M._saturated() end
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
