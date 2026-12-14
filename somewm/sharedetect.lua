-- Privacy indicators + auto Do Not Disturb.
--   * red screen icon (and DND) while the screen is being shared
--   * red camera icon while an app has the camera open
--
-- Screen sharing on wlroots goes through xdg-desktop-portal-wlr, which feeds
-- the share as a PipeWire Video/Source node owned by its own process. To stay
-- event-driven (no polling), a filtered `dbus-monitor` sits idle on the
-- session bus and wakes only on the portal backend's ScreenCast.Start /
-- Session.Close traffic; each such event triggers one PipeWire check
-- (pw-dump | jq), which is the source of truth.
--
-- DND is switched on when sharing starts and off when it ends, but only if
-- it was this module that switched it on: a DND you set by hand is left alone.
-- Camera: every 2s read the camera's USB runtime power state from sysfs (no
-- subprocess; autosuspend parks an unused camera). When it turns "active",
-- one `fuser` confirms an app (not pipewire/wireplumber probing it) holds a
-- /dev/video* node; re-confirmed every 30s while active.
--   require("sharedetect").setup()
--   require("sharedetect").widget()  -- red icons for the clock pill, shown only while active
--   require("sharedetect").sharing / .camera   -- current state (bool)
local awful   = require("awful")
local gears   = require("gears")
local naughty = require("naughty")

local M = { sharing = false, camera = false }
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

-- "we switched DND on" survives a hot reload (awesome.restart resets Lua)
local FLAG = (os.getenv("XDG_CACHE_HOME") or os.getenv("HOME") .. "/.cache") .. "/somewm/sharedetect-dnd"
local function flag_get() local f = io.open(FLAG, "r"); if f then f:close(); return true end; return false end
local function flag_set(on)
    if on then
        local f = io.open(FLAG, "w"); if f then f:write("1"); f:close() end
    else
        os.remove(FLAG)
    end
end
local we_set_dnd = flag_get()

-- ids of portal-wlr screencast streams (one per line)
local CHECK_CMD = [[
pw-dump 2>/dev/null | jq '
  [ .[] | select(.type == "PipeWire:Interface:Client"
                 and .info.props["application.process.binary"] == "xdg-desktop-portal-wlr") | .id ] as $c
  | [ .[] | select(.type == "PipeWire:Interface:Node"
                   and .info.props["media.class"] == "Video/Source"
                   and ((.info.props["client.id"] // -1) as $id | $c | index($id)) != null) ]
  | .[].id' 2>/dev/null
]]

local function set_sharing(on)
    if on == M.sharing then return end
    M.sharing = on
    if on then
        if not naughty.suspended then
            naughty.suspended = true
            we_set_dnd = true
            flag_set(true)
        end
    elseif we_set_dnd then
        naughty.suspended = false
        we_set_dnd = false
        flag_set(false)
    end
    -- clock DND mark + panel follow (they don't watch the property)
    local ok, bw = pcall(require, "barwidgets")
    if ok and bw.refresh then bw.refresh() end
    awesome.emit_signal("sharedetect::changed", on)
end

------------------------------------------------------------------ camera
local cam_status_files = {}   -- USB power/runtime_status of each camera
local function read_first(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*l")
    f:close()
    return v
end

local function set_camera(on)
    if on == M.camera then return end
    M.camera = on
    awesome.emit_signal("sharedetect::camera", on)
end

-- "pid comm" of every process except the media daemons holding a video node
local CAM_USERS_CMD = [[
for p in $(fuser /dev/video* 2>/dev/null); do
  c=$(cat /proc/$p/comm 2>/dev/null)
  case "$c" in pipewire|wireplumber|"") ;; *) echo "$p $c";; esac
done | sort -u
]]
local confirming = false
local function confirm_camera()
    if confirming then return end
    confirming = true
    awful.spawn.easy_async_with_shell(CAM_USERS_CMD, function(out)
        confirming = false
        local pids, names, seen = {}, {}, {}
        for pid, comm in out:gmatch("(%d+) ([^\n]+)") do
            pids[#pids + 1] = tonumber(pid)
            if not seen[comm] then seen[comm] = true; names[#names + 1] = comm end
        end
        M.camera_pids = pids
        M.camera_users = #names > 0 and table.concat(names, ", ") or nil
        set_camera(#pids > 0)
    end)
end

local was_active, since_confirm = false, 0
local function poll_camera()
    local active = false
    for _, f in ipairs(cam_status_files) do
        if read_first(f) == "active" then active = true; break end
    end
    if not active then
        was_active = false
        set_camera(false)
        return
    end
    since_confirm = since_confirm + 1
    if not was_active or since_confirm >= 15 then   -- on wake, then every 30s
        was_active, since_confirm = true, 0
        confirm_camera()
    end
end

-- The app holding the camera can't be made to let go (it has /dev/video*
-- open itself), so jump to its window: the camera is turned off there. The
-- holder is often a child process (browser content process), so walk up the
-- parent chain to a pid that owns a window.
local function ppid_of(pid)
    local st = read_first("/proc/" .. pid .. "/stat")
    return st and tonumber(st:match("^%d+ %b() %S+ (%d+)"))
end
function M.raise_camera_app()
    local by_pid = {}
    for _, c in ipairs(client.get()) do if c.pid then by_pid[c.pid] = c end end
    for _, pid in ipairs(M.camera_pids or {}) do
        local p, hops = pid, 0
        while p and p > 1 and hops < 20 do
            if by_pid[p] then by_pid[p]:jump_to(); return true end
            p, hops = ppid_of(p), hops + 1
        end
    end
    return false
end

------------------------------------------------------------------ widget
local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function red_icon(name)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"),
        require("ui").C.red)
end

function M.widget()
    local function ind(name, tip_fn)
        -- sized for the clock pill (next to its DND mark), centred like it
        local w = wibox.widget {
            { image = red_icon(name), resize = true, forced_width = dpi(14), forced_height = dpi(14),
              widget = wibox.widget.imagebox },
            valign = "center", halign = "center",
            widget = wibox.container.place,
            visible = false,
        }
        awful.tooltip { objects = { w }, timer_function = tip_fn }
        return w
    end
    local share = ind("screen-share", function() return "Screen is being shared (Do Not Disturb on)" end)
    local cam = ind("cam-on", function()
        return "Camera in use" .. (M.camera_users and (": " .. M.camera_users) or "")
    end)
    share:buttons { awful.button({}, 1, M.stop_sharing) }
    cam:buttons { awful.button({}, 1, M.raise_camera_app) }
    local w = wibox.widget { share, cam, spacing = dpi(4), layout = wibox.layout.fixed.horizontal }
    -- hide the whole group when idle, so it adds no gap to the clock
    local function sync()
        share.visible, cam.visible = M.sharing, M.camera
        w.visible = M.sharing or M.camera
    end
    sync()
    awesome.connect_signal("sharedetect::changed", sync)
    awesome.connect_signal("sharedetect::camera", sync)
    return w
end

local function stream_ids(out)
    local ids = {}
    for id in out:gmatch("%d+") do ids[#ids + 1] = id end
    return ids
end

function M.check()
    awful.spawn.easy_async_with_shell(CHECK_CMD, function(out)
        set_sharing(#stream_ids(out) > 0)
    end)
end

-- Stop sharing: destroy the portal's PipeWire stream(s). The sharing app sees
-- the stream end, same as its own "stop sharing" button.
function M.stop_sharing()
    awful.spawn.easy_async_with_shell(CHECK_CMD, function(out)
        for _, id in ipairs(stream_ids(out)) do
            awful.spawn({ "pw-cli", "destroy", id }, false)
        end
        gears.timer.start_new(1, function() M.check(); return false end)
    end)
end

-- The node appears only after the user picks what to share and goes away a
-- moment after Close, so check a few times after each portal event.
local burst
local function check_soon()
    if burst then burst:stop() end
    local left = 4
    burst = gears.timer {
        timeout = 1.5, autostart = true, call_now = true,
        callback = function()
            M.check()
            left = left - 1
            if left <= 0 then burst:stop(); burst = nil end
        end,
    }
end

local MATCH = {
    "type='method_call',interface='org.freedesktop.impl.portal.ScreenCast',member='Start'",
    "type='method_call',interface='org.freedesktop.impl.portal.Session',member='Close'",
    "type='signal',interface='org.freedesktop.impl.portal.Session',member='Closed'",
    "type='signal',interface='org.freedesktop.portal.Session',member='Closed'",
}

local started = false
function M.setup()
    if started then return end
    started = true
    local pid, dying
    local function watch()
        if dying then return end
        local cmd = { "dbus-monitor", "--session" }
        for _, m in ipairs(MATCH) do cmd[#cmd + 1] = m end
        pid = awful.spawn.with_line_callback(cmd, {
            stdout = function(line)
                -- one header line per matched message; ignore the bodies
                if line:match("^method call") or line:match("^signal") then
                    if not line:find("NameAcquired", 1, true) and not line:find("NameLost", 1, true) then
                        check_soon()
                    end
                end
            end,
            exit = function()
                pid = nil
                if dying then return end
                gears.timer.start_new(5, function() watch(); return false end)
            end,
        })
        if type(pid) ~= "number" then pid = nil end
    end
    watch()
    -- hot reload (awesome.restart) emits "exit": don't leak the monitor
    awesome.connect_signal("exit", function()
        dying = true
        if pid then awesome.kill(pid, 15) end
    end)

    -- camera: the USB device behind each /dev/video* node (found once)
    awful.spawn.easy_async_with_shell(
        [[for v in /sys/class/video4linux/video*; do d=$(readlink -f "$v/device"); ]] ..
        [[d=${d%/*}; [ -r "$d/power/runtime_status" ] && echo "$d/power/runtime_status"; done | sort -u]],
        function(out)
            for line in out:gmatch("[^\n]+") do cam_status_files[#cam_status_files + 1] = line end
            if #cam_status_files > 0 then
                gears.timer { timeout = 2, autostart = true, call_now = true, callback = poll_camera }
            end
        end)
    -- already sharing when the config (re)loads? (M.sharing starts false, so
    -- a share that ended during the reload is caught by the flag below)
    awful.spawn.easy_async_with_shell(CHECK_CMD, function(out)
        local on = #stream_ids(out) > 0
        if on then set_sharing(true)     -- keeps a DND set before the reload
        elseif we_set_dnd then M.sharing = true; set_sharing(false) end
    end)
end

return M
