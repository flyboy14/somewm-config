-- drives.lua: removable drives in the bar (GNOME-style).
--   * hidden while no removable drive is plugged in
--   * eject icon otherwise; click → dropdown listing its filesystems:
--       mounted   → row click opens the folder, ⏏ unmounts (locks LUKS,
--                   powers the drive off once nothing on it is mounted)
--       unmounted → row click mounts it
--       locked LUKS → row click asks for the passphrase and unlocks it
--   * network drives: rclone mounts run by systemd --user services named
--     rclone* (discovered from their ExecStart, nothing hard-coded). The icon
--     also shows while one is mounted; ⏏ stops its service, a click on a
--     stopped one starts it. Polled (no D-Bus events for FUSE mounts).
--                   (automount then mounts the unlocked filesystem)
--   * automount (cfg.automount): a filesystem that newly APPEARS unmounted is
--     mounted + "Open" notification. One you unmount/eject stays unmounted
--     while plugged in (only a re-plug is new). The set of devices already
--     seen lives in $XDG_RUNTIME_DIR, so a config reload re-mounts nothing,
--     while a fresh login mounts what's plugged in (like GNOME).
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
local cfg = { file_manager = { "worker" }, poll = 60, automount = true,
              net_poll = 15, net_names = {} }   -- net_names: { [unit] = "Label" }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end

local state = { fs = {}, net = {} }  -- removable filesystems; network (rclone) mounts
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
    local unlocked = {}   -- LUKS partitions that already have a cleartext child
    for _, e in ipairs(order) do
        if e.type == "crypt" and e.pkname ~= "" then unlocked[e.pkname] = true end
    end
    local fs = {}
    for _, e in ipairs(order) do
        local d = disk_of(e)
        local removable = d and d.type == "disk" and (d.hotplug == "1" or d.rm == "1")
        -- a filesystem we can mount (skip LUKS containers / LVM PVs / swap)
        local mountable = e.fstype ~= "" and e.fstype ~= "crypto_LUKS"
            and e.fstype ~= "LVM2_member" and e.fstype ~= "swap"
        if removable and e.fstype == "crypto_LUKS" and not unlocked[e.name] then
            fs[#fs + 1] = {
                dev = e.name, disk = d.name, locked = true,
                label = e.label ~= "" and e.label or nil, size = e.size, fstype = e.fstype,
                model = ((d.vendor or "") .. " " .. (d.model or "")):gsub("^%s+", ""):gsub("%s+$", ""),
            }
        elseif removable and mountable then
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

local automount   -- forward (needs the actions below)

-- icon visible: a removable drive is plugged in, or a network drive is mounted
local function shown()
    if #state.fs > 0 then return true end
    for _, n in ipairs(state.net) do if n.mounted then return true end end
    return false
end

local function update()
    local vis = shown()
    for w in pairs(outers) do w.visible = vis end
    if popup and popup.visible then
        if #state.fs == 0 and #state.net == 0 then popup.visible = false else render_popup() end
    end
end

local function apply(fs)
    if automount then automount(fs) end
    state.fs = fs
    update()
end

function M.refresh()
    awful.spawn.easy_async(LSBLK, function(out) apply(parse(out or "")) end)
end

-- Network drives: U<TAB>unit<TAB>ExecStart per rclone* user service, then
-- M<TAB>target per mounted fuse.rclone filesystem.
local NET_CMD = [[
systemctl --user list-unit-files --type=service --no-legend 'rclone*' 2>/dev/null | while read -r u _; do
  case "$u" in *@.service) continue ;; esac
  printf 'U	%s	%s
' "$u" "$(systemctl --user show -p ExecStart --value "$u" | head -1)"
done
findmnt -rn -t fuse.rclone -o TARGET | sed 's/^/M	/'
]]

local function parse_net(out)
    local units, mounted = {}, {}
    for line in out:gmatch("[^\n]+") do
        local kind, a, b = line:match("^(%u)\t([^\t]*)\t?(.*)$")
        if kind == "U" then
            local path = b:match("argv%[%]=%S*rclone%s+mount%s+%S+%s+(%S+)")
            if path then units[#units + 1] = { unit = a, path = path } end
        elseif kind == "M" then
            mounted[(a:gsub("\\x20", " "))] = true
        end
    end
    for _, n in ipairs(units) do
        n.mounted = mounted[n.path] == true
        n.name = cfg.net_names[n.unit] or n.path:match("[^/]+$") or n.unit
    end
    table.sort(units, function(x, y) return x.name < y.name end)
    return units
end

function M.refresh_net()
    awful.spawn.easy_async({ "sh", "-c", NET_CMD }, function(out)
        state.net = parse_net(out or "")
        update()
    end)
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

-- folders open in the running Worker when there is one (fileopen.lua)
local function open_folder(path)
    if cfg.file_manager[1] == "worker" then return require("fileopen").open(path) end
    local argv = gears.table.clone(cfg.file_manager)
    argv[#argv + 1] = path
    awful.spawn(argv)
end

local function open(f)
    if not f.mount then return mount(f) end
    open_folder(f.mount)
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

-- ------------------------------------------------------------------ unlock
-- Passphrase box: a keygrabber collects the text (shown as dots); the
-- passphrase reaches udisksctl through a 0600 key file in $XDG_RUNTIME_DIR
-- that is deleted as soon as udisksctl exits (never on a command line).
local pw = { popup = nil, grabber = nil, text = "", f = nil, err = nil, busy = false }
local GLib = require("lgi").GLib

local function pw_render()
    local dots = string.rep("•", GLib.utf8_strlen(pw.text, -1))
    local entry = pw.busy and string.format('<span foreground="%s">Unlocking…</span>', P.dim)
        or (dots ~= "" and dots .. "▏" or string.format('<span foreground="%s">Passphrase</span>', P.dim))
    pw.popup.widget = wibox.widget {
        {
            { markup = string.format("Unlock <b>%s</b>", gears.string.xml_escape(name_of(pw.f))),
              widget = wibox.widget.textbox },
            { markup = string.format('<span foreground="%s" size="small">%s · %s</span>', P.dim,
                  gears.string.xml_escape(pw.f.size), gears.string.xml_escape(pw.f.dev)),
              widget = wibox.widget.textbox },
            {
                { { markup = entry, widget = wibox.widget.textbox },
                  left = dpi(10), right = dpi(10), top = dpi(8), bottom = dpi(8),
                  widget = wibox.container.margin },
                bg = P.bg1, shape = ui.rounded(dpi(6)), widget = wibox.container.background,
            },
            pw.err and { markup = string.format('<span foreground="%s">%s</span>', P.red,
                  gears.string.xml_escape(pw.err)), wrap = "word", widget = wibox.widget.textbox } or nil,
            { markup = string.format('<span foreground="%s" size="small">↵ unlock · Esc cancel</span>', P.dim),
              halign = "center", widget = wibox.widget.textbox },
            spacing = dpi(8),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(12),
        widget  = wibox.container.margin,
    }
end

local function pw_close()
    pw.text, pw.err, pw.busy = "", nil, false
    if pw.grabber then pw.grabber:stop(); pw.grabber = nil end
    if pw.popup then pw.popup.visible = false end
end

local function pw_submit()
    if pw.busy or pw.text == "" then return end
    local f = pw.f
    local key = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/somewm-unlock-" .. tostring(GLib.get_monotonic_time())
    os.execute("umask 077; : > '" .. key .. "'")   -- create 0600 first, then write
    local fh = io.open(key, "w")
    if not fh then pw.err = "Couldn't create the key file"; return pw_render() end
    fh:write(pw.text)
    fh:close()
    pw.text, pw.busy, pw.err = "", true, nil
    pw_render()
    awful.spawn.easy_async({ "sh", "-c",
        'udisksctl unlock --no-user-interaction -b "$1" --key-file "$2"; rc=$?; rm -f "$2"; exit $rc',
        "sh", f.dev, key }, function(out, err, _, code)
        pw.busy = false
        if code == 0 then
            pw_close()
            M.refresh()   -- the cleartext device appears → automount mounts it
        else
            local msg = ((err or "") ~= "" and err or out or ""):gsub("%s+$", "")
            pw.err = (msg:find("not permitted") or msg:find("passphrase") or msg:find("No key available"))
                and "Wrong passphrase, try again." or msg
            if pw.popup and pw.popup.visible then pw_render() end
        end
    end)
end

local function unlock(f)
    if not pw.popup then
        pw.popup = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            minimum_width = dpi(340), maximum_width = dpi(340),
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = P.accent,
            shape = ui.rounded(dpi(8)),
        }
        ui.on_accent(function(col) if pw.popup then pw.popup.border_color = col end end)
        pcall(function() require("mousewarp").attach(pw.popup) end)
    end
    pw_close()
    pw.f = f
    pw_render()
    -- fixed spot like the pickers: centred, 12% down the focused screen
    local s = awful.screen.focused()
    local wa, bw = s.workarea, pw.popup.border_width or 0
    pw.popup.screen = s
    pw.popup.x = wa.x + math.floor((wa.width - dpi(340) - 2 * bw) / 2)
    pw.popup.y = wa.y + math.floor(wa.height * 0.12)
    pw.popup.visible = true
    pw.grabber = awful.keygrabber {
        autostart = true,
        keypressed_callback = function(_, mods, key) M._pw_key(mods, key) end,
        stop_callback = function() if pw.popup then pw.popup.visible = false end end,
    }
end

-- passphrase box keys (separate so tests can drive it: headless input never
-- reaches keygrabbers)
function M._pw_key(mods, key)
    local ctrl = false
    for _, m in ipairs(mods) do if m == "Control" then ctrl = true end end
    if key == "Escape" then return pw_close() end
    if key == "Return" or key == "KP_Enter" then return pw_submit() end
    if pw.busy then return end
    if key == "BackSpace" then
        local n = GLib.utf8_strlen(pw.text, -1)
        pw.text = (ctrl or n <= 1) and "" or GLib.utf8_substring(pw.text, 0, n - 1)
    elseif ctrl and require("kbfix").latin(key) == "u" then
        pw.text = ""
    elseif not ctrl and key == "space" then
        pw.text = pw.text .. " "
    elseif not ctrl and GLib.utf8_validate(key, -1) and GLib.utf8_strlen(key, -1) == 1 then
        pw.text = pw.text .. key
    else
        return
    end
    pw.err = nil
    pw_render()
end
M._unlock = unlock   -- test hook
M._pw = pw

-- ------------------------------------------------------------------ automount
local SEEN = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/somewm-drives-seen"

local function load_seen()
    local t, f = {}, io.open(SEEN, "r")
    if f then
        for line in f:lines() do t[line] = true end
        f:close()
    end
    return t
end

local function save_seen(fs)
    local f = io.open(SEEN, "w")
    if not f then return end
    for _, x in ipairs(fs) do f:write(x.dev, "\n") end
    f:close()
end

local function mounted_notify(f, mnt)
    local n = naughty.notification {
        title = name_of(f) .. " mounted", text = mnt or "", timeout = 6,
        actions = { naughty.action { name = "Open" } },
    }
    local function go() open({ dev = f.dev, mount = mnt }) end
    n.actions[1]:connect_signal("invoked", go)
    pcall(function() require("barwidgets").set_open_handler(n, go) end)   -- banner/list click
end

automount = function(fs)
    local seen = load_seen()
    for _, f in ipairs(fs) do
        if cfg.automount and not seen[f.dev] and not f.mount and not f.locked then
            run({ "udisksctl", "mount", "--no-user-interaction", "-b", f.dev }, function(ok, msg)
                if ok then
                    -- "Mounted /dev/sdb1 at /run/media/user/LABEL"
                    mounted_notify(f, msg:match(" at (.+)$"))
                else
                    notify("Couldn't mount " .. name_of(f), msg, "critical")
                end
                M.refresh()
            end)
        end
    end
    save_seen(fs)   -- present now = seen; removed devices drop out (re-plug = new)
end

-- ------------------------------------------------------------------ network actions
local function net_start(n)
    run({ "systemctl", "--user", "start", n.unit }, function(ok, msg)
        if not ok then notify("Couldn't mount " .. n.name, msg, "critical") end
        gears.timer.start_new(1, function() M.refresh_net(); return false end)   -- FUSE needs a moment
    end)
end

local function net_stop(n)
    run({ "systemctl", "--user", "stop", n.unit }, function(ok, msg)
        if ok then notify(n.name .. " unmounted", "Stopped " .. n.unit .. ". Click it in the list to mount again.")
        else notify("Couldn't unmount " .. n.name, msg, "critical") end
        M.refresh_net()
    end)
end

local function net_open(n)
    if not n.mounted then return net_start(n) end
    open_folder(n.path)
end

-- ------------------------------------------------------------------ dropdown
local ROW_W = dpi(300)

local function row(f)
    local title = string.format('<span foreground="%s">%s</span>', P.fg, gears.string.xml_escape(name_of(f)))
    local sub = f.locked and string.format("%s · encrypted, click to unlock", f.size)
        or f.mount and string.format("%s · %s", f.size, f.mount)
        or string.format("%s · not mounted, click to mount", f.size)
    local text = wibox.widget {
        { markup = title, ellipsize = "end", widget = wibox.widget.textbox },
        { markup = string.format('<span foreground="%s" size="small">%s</span>', P.dim, gears.string.xml_escape(sub)),
          ellipsize = "middle", widget = wibox.widget.textbox },
        layout = wibox.layout.fixed.vertical,
    }
    local left = wibox.widget {
        {
            { image = f.locked and icon("lock", P.dim) or icon("drive", f.mount and P.fg or P.dim), resize = true,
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
    left:buttons(awful.button({}, 1, function()
        popup.visible = false
        if f.locked then unlock(f) else open(f) end
    end))
    return box
end

local function net_row(n)
    local sub = n.mounted and n.path or "not mounted, click to mount"
    local left = wibox.widget {
        {
            { image = icon("cloud", n.mounted and P.fg or P.dim), resize = true,
              forced_width = dpi(18), forced_height = dpi(18), widget = wibox.widget.imagebox },
            valign = "center", widget = wibox.container.place,
        },
        {
            { markup = string.format('<span foreground="%s">%s</span>', n.mounted and P.fg or P.dim,
                  gears.string.xml_escape(n.name)), ellipsize = "end", widget = wibox.widget.textbox },
            { markup = string.format('<span foreground="%s" size="small">%s</span>', P.dim,
                  gears.string.xml_escape(sub)), ellipsize = "middle", widget = wibox.widget.textbox },
            layout = wibox.layout.fixed.vertical,
        },
        spacing = dpi(10),
        layout  = wibox.layout.fixed.horizontal,
    }
    local btn
    if n.mounted then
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
        btn:buttons(awful.button({}, 1, function() net_stop(n) end))
        awful.tooltip { objects = { btn }, text = "Unmount (stops " .. n.unit .. ")" }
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
    left:buttons(awful.button({}, 1, function() popup.visible = false; net_open(n) end))
    return box
end

local function heading(text)
    return { markup = string.format('<span foreground="%s">%s</span>', P.dim, text),
             widget = wibox.widget.textbox }
end

render_popup = function()
    local rows = { spacing = dpi(2), layout = wibox.layout.fixed.vertical }
    if #state.fs > 0 then
        rows[#rows + 1] = heading("Removable Devices")
        for _, f in ipairs(state.fs) do rows[#rows + 1] = row(f) end
    end
    if #state.net > 0 then
        if #state.fs > 0 then
            rows[#rows + 1] = wibox.widget { forced_height = dpi(6), widget = wibox.container.background }
        end
        rows[#rows + 1] = heading("Network Drives")
        for _, n in ipairs(state.net) do rows[#rows + 1] = net_row(n) end
    end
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
    if #state.fs == 0 and #state.net == 0 then return end
    M.refresh_net()   -- network state is polled: freshen it while the list is open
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
                t[#t + 1] = name_of(f) .. (f.locked and " — locked" or f.mount and (" — " .. f.mount) or " — not mounted")
            end
            for _, n in ipairs(state.net) do
                if n.mounted then t[#t + 1] = n.name .. " — " .. n.path end
            end
            return #t > 0 and table.concat(t, "\n") or "No removable devices"
        end,
    }
    local outer = wrap and wrap(w) or w
    outer.visible = shown()
    outers[outer] = true
    return outer
end

function M.setup(args) for k, v in pairs(args or {}) do cfg[k] = v end end

M._apply, M._parse, M._parse_net = apply, parse, parse_net   -- test hooks
M._set_net = function(out) state.net = parse_net(out); update() end

require("dbuswatch").on_udisks(M.refresh)
gears.timer { timeout = cfg.poll, autostart = true, callback = M.refresh }   -- fallback
gears.timer { timeout = cfg.net_poll, autostart = true, callback = M.refresh_net }
M.refresh_net()
M.refresh()

return M
