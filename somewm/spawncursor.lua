-- Busy cursor on the wallpaper while a GUI app starts, and only then.
-- Replaces awful.startup_notification's cursor (beautiful.enable_spawn_cursor
-- = false in rc.lua), which fired for every awful.spawn and, on Wayland, kept
-- a frozen "watch" for 20s after CLI spawns (they never use their token).
--
-- GUI = the executable of a non-terminal .desktop entry. The cursor goes back
-- when that app maps a window (pid / startup id / class match), activates with
-- its token, its process exits (single-instance apps hand off and quit), or
-- after M.timeout seconds.
local gears = require("gears")
local lgi = require("lgi")
local Gio = lgi.Gio

local M = { timeout = 10, cursor = "progress", normal = "left_ptr" }

-- args that start an app hidden in the tray: no window will come
local HIDDEN_ARGS = { ["--silent"] = true, ["-s"] = true, ["--hidden"] = true,
    ["--minimized"] = true, ["--start-minimized"] = true, ["--background"] = true,
    ["--tray"] = true }
local SHELLS = { sh = true, bash = true, zsh = true, dash = true }

local gui = {}        -- executable basename (lower) -> true
local pending = {}    -- key -> { pid, snid, name, since }

local function base(p) return p and (p:match("([^/]+)$") or p):lower() end

-- argv of a string|table command, shell -c unwrapped
local function words(cmd)
    local t = {}
    if type(cmd) == "table" then
        for _, w in ipairs(cmd) do t[#t + 1] = tostring(w) end
    else
        for w in tostring(cmd):gmatch("%S+") do t[#t + 1] = w end
    end
    if SHELLS[base(t[1] or "")] and t[2] == "-c" then
        local script = type(cmd) == "table" and cmd[3]
            or tostring(cmd):match("%-c%s+(.+)$")
        if script then return words((script:gsub("^[\"']", ""):gsub("[\"']$", ""))) end
    end
    return t
end

-- every .desktop file in the XDG dirs, also ones shadowed by a user copy
-- (~/.local firefox.desktop runs firefox-link; plain "firefox" is GUI too)
local function load_gui()
    gui = {}
    local GLib = lgi.GLib
    local dirs = { GLib.get_user_data_dir() }
    for _, d in ipairs(GLib.get_system_data_dirs()) do dirs[#dirs + 1] = d end
    for _, d in ipairs(dirs) do
        local dir = Gio.File.new_for_path(d .. "/applications")
        local en = dir:enumerate_children("standard::name", 0)
        while en do
            local info = en:next_file()
            if not info then break end
            local name = info:get_name()
            if name:match("%.desktop$") then
                -- GLib.KeyFile: Gio.DesktopAppInfo moved to GioUnix in new GLib
                local kf = GLib.KeyFile()
                if pcall(kf.load_from_file, kf, d .. "/applications/" .. name, 0) then
                    local G = "Desktop Entry"
                    local exec = kf:get_string(G, "Exec")
                    local term = kf:get_string(G, "Terminal")
                    local w = exec and words(exec)[1]
                    if w and w ~= "env" and term ~= "true" then gui[base(w)] = true end
                end
            end
        end
        if en then en:close() end
    end
end

local function gui_name(cmd)
    local t = words(cmd)
    local i = 1
    while t[i] and (t[i] == "env" or t[i]:match("^[%w_]+=")) do i = i + 1 end
    local name = t[i] and base(t[i])
    if not name or not gui[name] then return nil end
    for j = i + 1, #t do if HIDDEN_ARGS[t[j]] then return nil end end
    return name
end

local function update()
    local busy = next(pending) ~= nil
    pcall(root.cursor, busy and M.cursor or M.normal)
end

local function drop(key)
    if pending[key] then pending[key] = nil; update() end
end

local function alive(pid)
    local f = io.open("/proc/" .. pid .. "/stat")
    if not f then return false end
    local s = f:read("*l") or ""
    f:close()
    return not s:match("^%d+ %b() Z")   -- zombie = exited
end

local poll = gears.timer { timeout = 1, callback = function()
    local now = os.time()
    for k, p in pairs(pending) do
        if now - p.since >= M.timeout or (p.pid and not alive(p.pid)) then pending[k] = nil end
    end
    update()
    if not next(pending) then return false end
end }

local function comm(pid)
    local f = pid and io.open("/proc/" .. pid .. "/comm")
    if not f then return nil end
    local s = f:read("*l"); f:close()
    return s and s:lower()
end

function M.setup()
    load_gui()
    -- wrap awful.spawn (the module routes __call, spawn.once etc. through
    -- spawn.spawn); with_shell / easy_async never use startup notification
    local aspawn = require("awful.spawn")
    if not M._orig then M._orig = aspawn.spawn end
    local orig = M._orig
    aspawn.spawn = function(cmd, sn_rules, callback, ...)
        local pid, snid = orig(cmd, sn_rules, callback, ...)
        if type(pid) == "number" and (sn_rules ~= false or callback) then
            local name = gui_name(cmd)
            if name then
                pending[snid or pid] = { pid = pid, snid = snid, name = name, since = os.time() }
                update()
                if not poll.started then poll:start() end
            end
        end
        return pid, snid
    end

    local function by_id(ev) if ev and ev.id then drop(ev.id) end end
    awesome.connect_signal("spawn::completed", by_id)
    awesome.connect_signal("spawn::canceled", by_id)
    awesome.connect_signal("spawn::timeout", by_id)

    client.connect_signal("request::manage", function(c)
        if not next(pending) then return end
        local cls, inst, cm = (c.class or ""):lower(), (c.instance or ""):lower(), comm(c.pid)
        for k, p in pairs(pending) do
            if (c.pid and c.pid == p.pid) or (c.startup_id and c.startup_id == p.snid)
                    or cls == p.name or inst == p.name or cm == p.name
                    or (cls ~= "" and p.name:find(cls, 1, true) == 1) then
                pending[k] = nil
            end
        end
        update()
    end)
    M.pending, M.gui_name = pending, gui_name
end

return M
