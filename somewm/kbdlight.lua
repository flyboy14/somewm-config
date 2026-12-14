-- OSD for the ThinkPad keyboard backlight (Fn+Space cycles it in firmware).
-- The kernel signals firmware changes by sysfs_notify on brightness_hw_changed;
-- we poll(POLLPRI) it through a GLib IO watch and show osd "kbd".
local GLib = require("lgi").GLib

local M = {}
local DIR = "/sys/class/leds/tpacpi::kbd_backlight/"
local NAMES = { [0] = "Off", [1] = "Low", [2] = "High" }

local function read(f)
    local h = io.open(DIR .. f); if not h then return nil end
    local v = tonumber(h:read("*l")); h:close(); return v
end

function M.setup()
    if M._watch then return end
    local max = read("max_brightness")
    if not max then return end
    local ok, ch = pcall(GLib.IOChannel.new_file, DIR .. "brightness_hw_changed", "r")
    if not ok or not ch then return end
    ch:read_to_end()   -- a sysfs attribute must be read once to arm poll()
    local last = read("brightness")
    M._watch = GLib.io_add_watch(ch, GLib.PRIORITY_DEFAULT, { "PRI", "ERR" }, function()
        ch:seek_position(0, "SET")
        ch:read_to_end()
        local v = read("brightness")
        if v and v ~= last then
            last = v
            local names = max == 2 and NAMES or {}
            require("osd").show("kbd", v * 100 / max, nil, names[v] or (v .. "/" .. max))
        end
        return true
    end)
    M._ch = ch
end

return M
