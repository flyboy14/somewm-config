-- memguard.lua: keep app memory out of the compositor and watch the compositor's own.
--
-- 1. Apps launched with awful.spawn (keys, launcher, run-or-raise, spawn.once, ...)
--    run in their own transient scope under app.slice, like GNOME does, instead of
--    inside somewm.service. So somewm.service's memory is the compositor's alone,
--    a MemoryHigh on it can't throttle Firefox, and a compositor crash doesn't take
--    every app down through cgroup teardown. systemd-run --scope execs in place, so
--    the PID awful.spawn returns (startup notification, rules, kill) is unchanged.
--    Short-lived helpers (HELPERS) stay put: a scope per call would be waste.
-- 2. Logs the compositor's RSS + Lua heap at every load (so each hot-reload shows
--    in the journal) and warns once per GB crossed.

local gears = require("gears")
local naughty = require("naughty")
local spawn = require("awful.spawn")

local M = {}

local SYSTEMD_RUN = "/usr/bin/systemd-run"
local WARN_STEP_MB = 1024
local CHECK_EVERY = 60

local HELPERS = {
    busctl = true, gdbus = true, ["wl-copy"] = true, kill = true, pkill = true,
    systemctl = true, nmcli = true, playerctl = true, ["pw-cli"] = true,
    gapplication = true, ["notify-send"] = true, ["systemd-run"] = true,
    pactl = true, wpctl = true, brightnessctl = true,
}

-- Per-app scope properties, keyed by scope name (argv0 unless given).
-- qutebrowser: one runaway page (a live Jenkins console) once took 10 GB.
-- MemorySwapMax is needed too, or the excess just moves to swap. OOMPolicy=continue
-- makes the kernel's kill hit only the runaway renderer (that tab crashes); the
-- default, stop, would take the whole browser down.
local LIMITS = {
    qutebrowser = { "MemoryMax=8G", "MemorySwapMax=2G", "OOMPolicy=continue" },
}

local seq = 0

local function argv0(cmd)
    local first = type(cmd) == "table" and cmd[1] or tostring(cmd):match("^%s*(%S+)")
    return first and tostring(first):match("([^/]+)$")
end

--- Wrap cmd (string or argv table) so it runs in its own app.slice scope.
function M.scoped(cmd, name)
    seq = seq + 1
    local tag = (name or argv0(cmd) or "app"):gsub("[^%w_.-]", "_"):sub(1, 40)
    local unit = ("app-somewm-%s-%d%d.scope"):format(tag, os.time() % 100000, seq)
    local pre = { SYSTEMD_RUN, "--user", "--scope", "--slice=app.slice",
                  "--collect", "--quiet", "--unit=" .. unit,
                  -- by default systemd-run expands $VAR in the command ("$1" -> "")
                  "--expand-environment=no" }
    for _, p in ipairs(LIMITS[tag] or {}) do pre[#pre + 1] = "--property=" .. p end
    pre[#pre + 1] = "--"
    if type(cmd) == "table" then
        for _, a in ipairs(cmd) do pre[#pre + 1] = a end
        return pre
    end
    return table.concat(pre, " ") .. " " .. cmd   -- awesome.spawn shell-parses strings
end

if not spawn._memguard and gears.filesystem.file_executable(SYSTEMD_RUN) then
    spawn._memguard = true
    local orig = spawn.spawn
    -- awful.spawn's __call looks spawn.spawn up per call, so this covers
    -- awful.spawn(), spawn.once/single_instance/raise_or_spawn too.
    spawn.spawn = function(cmd, sn_rules, callback)
        local name = cmd and cmd ~= "" and argv0(cmd)
        if name and not HELPERS[name] then cmd = M.scoped(cmd, name) end
        return orig(cmd, sn_rules, callback)
    end
end

local function rss_mb()
    local f = io.open("/proc/self/status")
    if not f then return nil end
    local s = f:read("*a"); f:close()
    local kb = s:match("VmRSS:%s*(%d+)")
    return kb and tonumber(kb) / 1024
end

local function report(prefix)
    local mb = rss_mb()
    if not mb then return end
    local heap = collectgarbage("count") / 1024
    io.stderr:write(("somewm: memguard: %s RSS %.0f MB, Lua heap %.1f MB\n"):format(prefix, mb, heap))
    return mb, heap
end

report("load")

local warned = 0
local timer = gears.timer {
    timeout = CHECK_EVERY,
    autostart = true,
    callback = function()
        local mb = rss_mb()
        if not mb then return end
        local step = math.floor(mb / WARN_STEP_MB)
        if step > warned then
            warned = step
            local _, heap = report("WARN")
            naughty.notification {
                urgency = "critical",
                title = "somewm memory",
                message = ("Compositor RSS %.0f MB (Lua heap %.0f MB).\nLog out and back in to free it: a reload won't.")
                    :format(mb, heap or 0),
            }
        end
    end,
}
-- Release the GLib source on hot-reload instead of leaking it into the next state.
awesome.connect_signal("exit", function() timer:stop() end)

return M
