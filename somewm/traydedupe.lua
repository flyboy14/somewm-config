-- Remove orphaned tray (SNI) icons left behind by hot reloads.
--   require("traydedupe").setup()
-- awesome.restart() in somewm reloads Lua in-process: awful.systray starts
-- with an empty item table and re-probes its snapshot, creating NEW
-- systray_item objects, but the old ones stay in the compositor's C-side
-- array that wibox.widget.systray draws from (capi.systray_item.get_items()).
-- Every reload thus added another copy of each icon. Here a C-side item that
-- awful.systray no longer tracks is unregistered when it is plainly stale:
-- a tracked item has the same bus name + path (the re-probed twin), or its
-- bus name has no owner anymore (app restarted/exited). Items still being
-- set up (not yet tracked, owner alive, no twin) are left alone.
local lgi  = require("lgi")
local Gio  = lgi.Gio
local GLib = lgi.GLib
local gears = require("gears")

local M = {}

local function has_owner(bus, name)
    local ok, res = pcall(function()
        return bus:call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
            "NameHasOwner", GLib.Variant("(s)", { name }), GLib.VariantType("(b)"),
            Gio.DBusCallFlags.NONE, 500, nil)
    end)
    if not ok or not res then return true end   -- unsure: keep it
    return res[1]
end

local function field(it, f)
    local ok, v = pcall(function() return it[f] end)
    return ok and v or nil
end

function M.prune()
    local p = require("awful.systray")._private
    if not (p and p.items and systray_item and systray_item.get_items) then return 0 end
    local tracked, keys = {}, {}
    for key, it in pairs(p.items) do tracked[it] = true; keys[key] = true end
    local removed = 0
    for _, it in ipairs(systray_item.get_items()) do
        if not tracked[it] then
            local bus_name = field(it, "bus_name")
            local key = bus_name and (bus_name .. (field(it, "object_path") or "/StatusNotifierItem"))
            local stale = key and not (p.pending_items and p.pending_items[key])
                and (keys[key] or not (p.bus and has_owner(p.bus, bus_name)))
            if stale then
                pcall(function() systray_item.unregister(it) end)
                removed = removed + 1
            end
        end
    end
    if removed > 0 then awesome.emit_signal("systray::update") end
    return removed
end

function M.setup()
    -- re-probed twins appear shortly after a reload; prune as they land, plus
    -- a couple of delayed sweeps for slow D-Bus replies
    awesome.connect_signal("systray::added", function() gears.timer.delayed_call(M.prune) end)
    for _, t in ipairs { 1, 5, 15 } do
        gears.timer.start_new(t, function() M.prune(); return false end)
    end
end

return M
