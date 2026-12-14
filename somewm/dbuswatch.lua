-- System-bus change notifications for NetworkManager and BlueZ, so bar
-- widgets refresh on events instead of polling.
--   local dw = require("dbuswatch")
--   dw.on_nm(fn)            -- NM state/devices/connections changed (debounced)
--   dw.on_connectivity(fn)  -- NM connectivity / primary connection changed
--   dw.on_bluez(fn)         -- adapter power, device connect/pair/battery changed
--   dw.on_ppd(fn)           -- power profile changed (power-profiles-daemon / tuned-ppd)
--   dw.on_udisks(fn)        -- drive/filesystem added, removed, mounted or unmounted
-- The GDBus system connection belongs to the process and survives
-- awesome.restart() (in-process Lua reload); a subscription left behind would
-- call into a dead Lua state, so everything is unsubscribed on "exit".
local gears = require("gears")
local Gio   = require("lgi").Gio

local M = {}

local bus
local subs = {}
local handlers = { nm = {}, conn = {}, bluez = {}, ppd = {}, udisks = {} }

local function get_bus()
    if bus == nil then
        local ok, b = pcall(Gio.bus_get_sync, Gio.BusType.SYSTEM)
        bus = ok and b or false
    end
    return bus or nil
end

-- one debounced timer per kind: bursts of signals become one refresh
local timers = {}
local function fire(kind, delay)
    local t = timers[kind]
    if not t then
        t = gears.timer { timeout = delay, single_shot = true, callback = function()
            for _, fn in ipairs(handlers[kind]) do pcall(fn) end
        end }
        timers[kind] = t
    end
    t:again()
end

-- keys of the a{sv} "changed" dict in a PropertiesChanged signal
local function changed_keys(params)
    local keys = {}
    local ok = pcall(function()
        local d = params:get_child_value(1)
        for i = 0, d:n_children() - 1 do
            keys[d:get_child_value(i):get_child_value(0):get_string()] = true
        end
    end)
    return ok and keys or nil
end

local function subscribe(sender, iface, member, cb)
    local b = get_bus()
    if not b then return end
    local id = b:signal_subscribe(sender, iface, member, nil, nil, Gio.DBusSignalFlags.NONE,
        function(_, _, path, _, _, params) pcall(cb, path, params) end)
    if id and id > 0 then subs[#subs + 1] = id end
end

local started = false
local function start()
    if started then return end
    started = true

    -- NetworkManager: skip AccessPoint chatter (strength updates for every
    -- visible AP); the widgets keep a slow poll for signal strength.
    subscribe("org.freedesktop.NetworkManager", "org.freedesktop.DBus.Properties", "PropertiesChanged",
        function(path, params)
            local iface = params:get_child_value(0):get_string()
            if iface == "org.freedesktop.NetworkManager.AccessPoint"
                or iface == "org.freedesktop.NetworkManager.Device.Statistics" then return end
            fire("nm", 0.7)
            if iface == "org.freedesktop.NetworkManager" then
                local k = changed_keys(params)
                if k and (k.Connectivity or k.PrimaryConnection) then fire("conn", 3) end
            end
        end)
    subscribe("org.freedesktop.NetworkManager", "org.freedesktop.NetworkManager", "StateChanged",
        function() fire("nm", 0.7); fire("conn", 3) end)

    -- BlueZ: only state the widget shows (RSSI etc. fire constantly while scanning)
    local BT_KEYS = { Powered = true, Connected = true, Paired = true, Percentage = true, Alias = true }
    subscribe("org.bluez", "org.freedesktop.DBus.Properties", "PropertiesChanged",
        function(_, params)
            local k = changed_keys(params)
            if not k then return fire("bluez", 0.5) end
            for key in pairs(k) do if BT_KEYS[key] then return fire("bluez", 0.5) end end
        end)
    subscribe("org.bluez", "org.freedesktop.DBus.ObjectManager", "InterfacesAdded", function() fire("bluez", 0.5) end)
    subscribe("org.bluez", "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved", function() fire("bluez", 0.5) end)

    -- power-profiles-daemon (tuned-ppd): ActiveProfile changes
    subscribe("org.freedesktop.UPower.PowerProfiles", "org.freedesktop.DBus.Properties", "PropertiesChanged",
        function() fire("ppd", 0.2) end)

    -- UDisks2: drives/filesystems appear or vanish, mount points change
    subscribe("org.freedesktop.UDisks2", "org.freedesktop.DBus.ObjectManager", "InterfacesAdded", function() fire("udisks", 0.6) end)
    subscribe("org.freedesktop.UDisks2", "org.freedesktop.DBus.ObjectManager", "InterfacesRemoved", function() fire("udisks", 0.6) end)
    subscribe("org.freedesktop.UDisks2", "org.freedesktop.DBus.Properties", "PropertiesChanged",
        function(_, params)
            local iface = params:get_child_value(0):get_string()
            if iface == "org.freedesktop.UDisks2.Filesystem" or iface == "org.freedesktop.UDisks2.Block"
                or iface == "org.freedesktop.UDisks2.Drive" then fire("udisks", 0.6) end
        end)

    awesome.connect_signal("exit", function()
        local b = get_bus()
        for _, id in ipairs(subs) do pcall(function() b:signal_unsubscribe(id) end) end
        subs = {}
    end)
end

function M.on_nm(fn)           start(); table.insert(handlers.nm, fn) end
function M.on_connectivity(fn) start(); table.insert(handlers.conn, fn) end
function M.on_bluez(fn)        start(); table.insert(handlers.bluez, fn) end
function M.on_ppd(fn)          start(); table.insert(handlers.ppd, fn) end
function M.on_udisks(fn)       start(); table.insert(handlers.udisks, fn) end

return M
