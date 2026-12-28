-- org.freedesktop.ScreenSaver on the session bus, so apps that inhibit the
-- screensaver over D-Bus (VLC 3, Firefox/Chromium on some paths, Electron,
-- games) pause somewm's idle timers (auto-lock, screen-off) while they play.
-- Apps that use the Wayland idle-inhibit protocol (mpv, ...) already work
-- without this; GNOME provided this name before, somewm does not.
--   local ss = require("screensaver")
--   ss.setup()
--   ss.toggle_manual()   -- Mod4+Shift+i: user pause, independent of apps
--   ss.list()            -- active inhibitors, for debugging
-- awesome.idle_inhibit is owned here: it is true while the user pause is on
-- or any app holds a cookie or a config module holds it (M.hold, calls). A client that drops off the bus loses its
-- cookies, so a crashed player cannot block locking forever.
local lgi     = require("lgi")
local Gio     = lgi.Gio
local GLib    = lgi.GLib
local GObject = lgi.GObject

local M = {}

local BUS   = "org.freedesktop.ScreenSaver"
-- VLC 3 calls /ScreenSaver, most others /org/freedesktop/ScreenSaver
local PATHS = { "/org/freedesktop/ScreenSaver", "/ScreenSaver" }

local XML = [[
<node>
  <interface name="org.freedesktop.ScreenSaver">
    <method name="Inhibit">
      <arg name="application_name" type="s" direction="in"/>
      <arg name="reason_for_inhibit" type="s" direction="in"/>
      <arg name="cookie" type="u" direction="out"/>
    </method>
    <method name="UnInhibit"><arg name="cookie" type="u" direction="in"/></method>
    <method name="GetActive"><arg type="b" direction="out"/></method>
    <method name="SetActive"><arg type="b" direction="in"/><arg type="b" direction="out"/></method>
    <method name="GetActiveTime"><arg type="u" direction="out"/></method>
    <method name="Lock"/>
    <method name="SimulateUserActivity"/>
  </interface>
</node>]]

local IFACE = Gio.DBusNodeInfo.new_for_xml(XML).interfaces[1]

local manual = false
local cookies = {}       -- cookie -> { sender, app, reason }
local next_cookie = 0
local holds = {}         -- name -> true, config modules (callawake.lua)
local conn, owner_id, sub_id
local regs = {}

local function apply()
    awesome.idle_inhibit = manual or next(cookies) ~= nil or next(holds) ~= nil
end

-- pause requested by another config module, released with on = false
function M.hold(name, on)
    holds[name] = on and true or nil
    apply()
end

local function inhibit(sender, app, reason)
    next_cookie = next_cookie + 1
    cookies[next_cookie] = { sender = sender, app = app, reason = reason }
    apply()
    return next_cookie
end

local function uninhibit(cookie)
    cookies[cookie] = nil
    apply()
end

local function method_call(_, sender, _, _, method, params, inv)
    local args = params and params.value or {}
    if method == "Inhibit" then
        inv:return_value(GLib.Variant("(u)", { inhibit(sender, args[1] or "", args[2] or "") }))
    elseif method == "UnInhibit" then
        uninhibit(args[1])
        inv:return_value(GLib.Variant("()"))
    elseif method == "GetActive" or method == "SetActive" then
        inv:return_value(GLib.Variant("(b)", { false }))
    elseif method == "GetActiveTime" then
        inv:return_value(GLib.Variant("(u)", { 0 }))
    elseif method == "Lock" then
        awesome.lock()
        inv:return_value(GLib.Variant("()"))
    else   -- SimulateUserActivity: nothing to reset that the input itself doesn't
        inv:return_value(GLib.Variant("()"))
    end
end

local function on_bus_acquired(c)
    conn = c
    for _, path in ipairs(PATHS) do
        regs[#regs + 1] = conn:register_object(path, IFACE, GObject.Closure(method_call))
    end
    -- a client that leaves the bus (quit, crash) releases its cookies
    sub_id = conn:signal_subscribe("org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged",
        "/org/freedesktop/DBus", nil, Gio.DBusSignalFlags.NONE,
        function(_, _, _, _, _, params)
            local name, new = params[1], params[3]
            if new ~= "" then return end
            local changed = false
            for k, v in pairs(cookies) do
                if v.sender == name then cookies[k] = nil; changed = true end
            end
            if changed then apply() end
        end)
end

function M.toggle_manual()
    manual = not manual
    apply()
    return manual
end

function M.list()
    local out = {}
    for k, v in pairs(cookies) do
        out[#out + 1] = string.format("%d %s (%s) %s", k, v.app, v.sender, v.reason)
    end
    for k in pairs(holds) do out[#out + 1] = "hold: " .. k end
    table.sort(out)
    return (manual and "manual pause on\n" or "") .. table.concat(out, "\n")
end

local started = false
function M.setup()
    if started then return end
    started = true
    owner_id = Gio.bus_own_name(Gio.BusType.SESSION, BUS, Gio.BusNameOwnerFlags.NONE,
        GObject.Closure(on_bus_acquired), GObject.Closure(function() end), GObject.Closure(function() end))
    -- hot reload: release everything so the new state can own the name again
    -- (apps keep their old cookies; they re-inhibit on their next play)
    awesome.connect_signal("exit", function()
        if conn then
            for _, r in ipairs(regs) do pcall(function() conn:unregister_object(r) end) end
            if sub_id then pcall(function() conn:signal_unsubscribe(sub_id) end) end
        end
        if owner_id then pcall(Gio.bus_unown_name, owner_id) end
        conn, owner_id, sub_id, regs = nil, nil, nil, {}
    end)
end

return M
