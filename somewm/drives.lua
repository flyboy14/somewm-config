-- drives.lua: removable drives in the bar (GNOME-style).
--   * hidden while no removable drive is plugged in
--   * eject icon otherwise; click → dropdown listing its filesystems:
--       mounted   → row click opens the folder, ⏏ unmounts (locks LUKS,
--                   powers the drive off once nothing on it is mounted)
--       unmounted → row click mounts it (nothing auto-mounts outside GNOME)
-- Data: lsblk (removable = top-level disk with HOTPLUG or RM); refresh is
-- event-driven via UDisks2 D-Bus signals (dbuswatch.on_udisks) + slow poll.
--   local drives = require("drives")
--   drives.widget(wrap)  -- wrap(w) → outer widget (e.g. ui.hover); the OUTER
--                        -- one is hidden, so the hover padding goes too
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local ui        = require("ui")
local dpi       = beautiful.xresources.apply_dpi

local M = {}
local P = ui.C
local cfg = { file_manager = { "worker" }, poll = 60 }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end

local state = { fs = {} }            -- list of filesystems on removable drives
local outers = setmetatable({}, { __mode = "k" })
local popup, render_popup

local function notify(title, text, urgency)
    naughty.notification { title = title, text = text, timeout = 5, urgency = urgency }
end

-- ------------------------------------------------------------------ data
local LSBLK = { "lsblk", "-P", "-p", "-o",
    "NAME,PKNAME,TYPE,RM,HOTPLUG,FSTYPE,LABEL,SIZE,MOUNTPOINT,MODEL,VENDOR" }

local function parse(out)
    local by, order = {}, {}
    for line in out:gmatch("[^\n]+") do
        local e = {}
        for k, v in line:gmatch('(%u+)="(.-)"') do e[k:lower()] = v end
        if e.name then by[e.name] = e; order[#order + 1] = e end
    end
    local function disk_of(e)
        local seen = 0
        while e and e.pkname and e.pkname ~= "" and by[e.pkname] and seen < 8 do
            e, seen = by[e.pkname], seen + 1
        end
        return e
    end
    local fs = {}
    for _, e in ipairs(order) do
        local d = disk_of(e)
        local removable = d and d.type == "disk" and (d.hotplug == "1" or d.rm == "1")
        -- a filesystem we can mount (skip LUKS containers / LVM PVs / swap)
        local mountable = e.fstype ~= "" and e.fstype ~= "crypto_LUKS"
            and e.fstype ~= "LVM2_member" and e.fstype ~= "swap"
        if removable and mountable then
            local parent = by[e.pkname]
            fs[#fs + 1] = {
                dev   = e.name,
                disk  = d.name,
                label = e.label ~= "" and e.label or nil,
                size  = e.size,
                fstype = e.fstype,
                mount = e.mountpoint ~= "" and e.mountpoint or nil,
                model = ((d.vendor or "") .. " " .. (d.model or "")):gsub("^%s+", ""):gsub("%s+$", ""),
                -- unlocked LUKS: lock the container after unmounting
                luks  = e.type == "crypt" and parent and parent.fstype == "crypto_LUKS" and parent.name or nil,
            }
        end
    end
    return fs
end

local function apply(fs)
    state.fs = fs
    for w in pairs(outers) do w.visible = #fs > 0 end
    if popup and popup.visible then
        if #fs == 0 then popup.visible = false else render_popup() end
    end
end

function M.refresh()
    awful.spawn.easy_async(LSBLK, function(out) apply(parse(out or "")) end)
end

-- ------------------------------------------------------------------ actions
local function run(argv, cb)
    awful.spawn.easy_async(argv, function(out, err, _, code)
        cb(code == 0, ((err or "") ~= "" and err or out or ""):gsub("%s+$", ""))
    end)
end

local function name_of(f)
    return f.label or (f.model ~= "" and f.model) or f.dev:match("[^/]+$")
end

local function mount(f)
    run({ "udisksctl", "mount", "--no-user-interaction", "-b", f.dev }, function(ok, msg)
        if not ok then notify("Couldn't mount " .. name_of(f), msg, "critical") end
        M.refresh()
    end)
end

local function open(f)
    if not f.mount then return mount(f) end
    local argv = gears.table.clone(cfg.file_manager)
    argv[#argv + 1] = f.mount
    awful.spawn(argv)
end

-- Unmount; lock its LUKS container; power the drive off when nothing else
-- on it is mounted any more (= GNOME's eject).
local function eject(f)
    run({ "udisksctl", "unmount", "--no-user-interaction", "-b", f.dev }, function(ok, msg)
        if not ok then
            notify("Couldn't unmount " .. name_of(f),
                msg:find("busy") and "Still in use: close files and windows on it, then try again." or msg,
                "critical")
            return M.refresh()
        end
        local function after_lock()
            local still = false
            for _, o in ipairs(state.fs) do
                if o.disk == f.disk and o.dev ~= f.dev and o.mount then still = true end
            end
            if still then
                notify(name_of(f) .. " unmounted", "Other volumes on this drive are still mounted.")
                return M.refresh()
            end
            run({ "udisksctl", "power-off", "--no-user-interaction", "-b", f.disk }, function(pok)
                notify(pok and (name_of(f) .. " can be removed") or (name_of(f) .. " unmounted"),
                    pok and "It's safe to unplug the drive." or "Unmounted; the drive couldn't be powered off.")
                M.refresh()
            end)
        end
        if f.luks then
            run({ "udisksctl", "lock", "--no-user-interaction", "-b", f.luks }, function() after_lock() end)
        else
            after_lock()
        end
    end)
end

-- ------------------------------------------------------------------ dropdown
local ROW_W = dpi(300)

local function row(f)
    local title = string.format('<span foreground="%s">%s</span>', P.fg, gears.string.xml_escape(name_of(f)))
    local sub = f.mount and string.format("%s · %s", f.size, f.mount)
        or string.format("%s · not mounted, click to mount", f.size)
    local text = wibox.widget {
        { markup = title, ellipsize = "end", widget = wibox.widget.textbox },
        { markup = string.format('<span foreground="%s" size="small">%s</span>', P.dim, gears.string.xml_escape(sub)),
          ellipsize = "middle", widget = wibox.widget.textbox },
        layout = wibox.layout.fixed.vertical,
    }
    local left = wibox.widget {
        {
            { image = icon("drive", f.mount and P.fg or P.dim), resize = true,
              forced_width = dpi(18), forced_height = dpi(18), widget = wibox.widget.imagebox },
            valign = "center", widget = wibox.container.place,
        },
        text,
        spacing = dpi(10),
        layout  = wibox.layout.fixed.horizontal,
    }
    local btn
    if f.mount then
        btn = wibox.widget {
            {
                { image = icon("eject", P.fg), resize = true,
                  forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox },
                margins = dpi(5), widget = wibox.container.margin,
            },
            shape  = ui.rounded(dpi(5)),
            widget = wibox.container.background,
        }
        btn:connect_signal("mouse::enter", function() btn.bg = P.accent .. "55" end)
        btn:connect_signal("mouse::leave", function() btn.bg = nil end)
        btn:buttons(awful.button({}, 1, function() eject(f) end))
        awful.tooltip { objects = { btn }, text = "Unmount and power off" }
    end
    local box = wibox.widget {
        {
            { left, nil, btn and { btn, valign = "center", widget = wibox.container.place },
              layout = wibox.layout.align.horizontal },
            left = dpi(10), right = dpi(6), top = dpi(6), bottom = dpi(6),
            widget = wibox.container.margin,
        },
        shape  = ui.rounded(dpi(6)),
        forced_width = ROW_W,
        widget = wibox.container.background,
    }
    box:connect_signal("mouse::enter", function() box.bg = P.bg1 end)
    box:connect_signal("mouse::leave", function() box.bg = nil end)
    -- the ⏏ button handles its own click; the rest of the row opens/mounts
    left:buttons(awful.button({}, 1, function() popup.visible = false; open(f) end))
    return box
end

render_popup = function()
    local rows = { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    rows[#rows + 1] = { markup = string.format('<span foreground="%s">Removable Devices</span>', P.dim),
                        widget = wibox.widget.textbox }
    for _, f in ipairs(state.fs) do rows[#rows + 1] = row(f) end
    popup.widget = wibox.widget { rows, margins = dpi(8), widget = wibox.container.margin }
end

function M.is_open() return popup ~= nil and popup.visible == true end
do  -- tooltips stay hidden while any bar dropdown is open (barwidgets wrapper)
    local prev = _G.somewm_dropdown_open
    _G.somewm_dropdown_open = function() return M.is_open() or (prev and prev() or false) end
end

function M.dropdown()
    if not popup then
        popup = awful.popup {
            widget       = wibox.widget.textbox(),
            ontop        = true,
            visible      = false,
            bg           = beautiful.bg_normal,
            border_width = dpi(2),
            border_color = P.accent,
            shape        = ui.rounded(dpi(8)),
        }
        popup:connect_signal("mouse::leave", function() popup.visible = false end)
        ui.on_accent(function(col) if popup then popup.border_color = col end end)
    end
    if popup.visible then popup.visible = false; return end
    if #state.fs == 0 then return end
    render_popup()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = ROW_W + 2 * dpi(8) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min(mc.x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    popup.visible = true
end

-- ------------------------------------------------------------------ widget
function M.widget(wrap)
    local img = wibox.widget { image = icon("eject", P.fg), resize = true,
        forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox }
    local w = wibox.widget { img, left = dpi(3), right = dpi(3), top = dpi(5), bottom = dpi(5),
        widget = wibox.container.margin }
    w:buttons(awful.button({}, 1, M.dropdown))
    awful.tooltip {
        objects = { w },
        timer_function = function()
            local t = {}
            for _, f in ipairs(state.fs) do
                t[#t + 1] = name_of(f) .. (f.mount and (" — " .. f.mount) or " — not mounted")
            end
            return #t > 0 and table.concat(t, "\n") or "No removable devices"
        end,
    }
    local outer = wrap and wrap(w) or w
    outer.visible = #state.fs > 0
    outers[outer] = true
    return outer
end

function M.setup(args) for k, v in pairs(args or {}) do cfg[k] = v end end

M._apply, M._parse = apply, parse   -- test hooks

require("dbuswatch").on_udisks(M.refresh)
gears.timer { timeout = cfg.poll, autostart = true, callback = M.refresh }   -- fallback
M.refresh()

return M
