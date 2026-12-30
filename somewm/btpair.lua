-- btpair.lua: "Pair new device…" popup of the Bluetooth menu (netwidgets.lua).
-- Scans, lists nearby devices; click one to pair, trust and connect it.
--   require("btpair").open()  .close()
-- bt-pair.py does the BlueZ side (scan, pairing agent) and lives only while the
-- popup is open. Closing the popup (Esc, ×) stops the scan / pairing.
local awful     = require("awful")
local wibox     = require("wibox")
local gears     = require("gears")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local lgi       = require("lgi")
local Gio       = lgi.Gio
local ui        = require("ui")
local dpi       = beautiful.xresources.apply_dpi
local esc       = gears.string.xml_escape
local P         = ui.C

local M = {}
local WIDTH, MAX_ROWS = dpi(320), 10
local KIND = {   -- BlueZ Icon -> what the row says
    ["audio-headset"] = "headset", ["audio-headphones"] = "headphones", ["audio-card"] = "audio",
    ["input-keyboard"] = "keyboard", ["input-mouse"] = "mouse", ["input-gaming"] = "gamepad",
    ["input-tablet"] = "tablet", phone = "phone", computer = "computer", printer = "printer",
    ["video-display"] = "display", ["camera-photo"] = "camera",
}

local popup
local helper            -- { stdin } of the running bt-pair.py
local st = {}           -- view: "list" | "pairing" | "confirm" | "code"

local function span(color, text, attrs)
    return string.format('<span foreground="%s" %s>%s</span>', color, attrs or "", esc(text))
end
local function label(markup, halign)
    return wibox.widget { markup = markup, halign = halign or "left", widget = wibox.widget.textbox }
end

local function button(text, fn, primary)
    local bg = wibox.widget {
        { label(span(primary and P.bg or P.fg, text), "center"),
          left = dpi(12), right = dpi(12), top = dpi(4), bottom = dpi(4), widget = wibox.container.margin },
        bg = primary and P.accent or P.bg1, shape = ui.rounded(dpi(6)), widget = wibox.container.background,
    }
    bg:connect_signal("mouse::enter", function() bg.bg = P.accent .. (primary and "cc" or "55") end)
    bg:connect_signal("mouse::leave", function() bg.bg = primary and P.accent or P.bg1 end)
    bg:buttons { awful.button({}, 1, fn) }
    return bg
end

local function send(...)
    if not helper then return end
    local line = table.concat({ ... }, "\t") .. "\n"
    pcall(function() helper.stdin:write_nonblocking(line) end)
end

local render

local function device_row(d)
    local row = wibox.widget {
        {
            { label(span(P.fg, d.name)), nil, label(span(P.dim, KIND[d.icon] or "", 'size="small"')),
              layout = wibox.layout.align.horizontal },
            left = dpi(8), right = dpi(8), top = dpi(5), bottom = dpi(5), widget = wibox.container.margin,
        },
        shape = ui.rounded(dpi(6)), forced_width = WIDTH, widget = wibox.container.background,
    }
    row:connect_signal("mouse::enter", function() row.bg = P.accent .. "55" end)
    row:connect_signal("mouse::leave", function() row.bg = nil end)
    row:buttons { awful.button({}, 1, function()
        if st.view ~= "list" then return end
        st.view, st.name, st.err = "pairing", d.name, nil
        send("pair", d.path)
        render()
    end) }
    return row
end

render = function()
    if not popup then return end
    local box = wibox.widget { spacing = dpi(6), forced_width = WIDTH, layout = wibox.layout.fixed.vertical }
    local actions = wibox.widget { spacing = dpi(8), layout = wibox.layout.fixed.horizontal }
    box:add(label(span(P.accent, st.view == "list" and "Pair new device" or "Pairing " .. (st.name or ""))))
    if st.view == "list" then
        if st.err then box:add(label(span(P.red, st.err))) end
        for i, d in ipairs(st.devices) do
            if i > MAX_ROWS then break end
            box:add(device_row(d))
        end
        box:add(label(span(P.dim, st.scanning and "Scanning… put the device in pairing mode"
            or #st.devices == 0 and "No devices found" or "Scan stopped", 'size="small"')))
        if not st.scanning then actions:add(button("Scan again", M.rescan, true)) end
        actions:add(button("Close", M.close))
    elseif st.view == "confirm" then
        box:add(label(span(P.fg, "Does the device show this code?")))
        box:add(label(span(P.accent, st.code, 'size="xx-large"'), "center"))
        actions:add(button("No", function() st.view = "pairing"; send("no"); render() end))
        actions:add(button("Yes, pair", function() st.view = "pairing"; send("yes"); render() end, true))
    else
        if st.view == "code" then
            box:add(label(span(P.fg, "Type this on the device, then Enter:")))
            box:add(label(span(P.accent, st.code, 'size="xx-large"'), "center"))
        else
            box:add(label(span(P.dim, "Connecting…")))
        end
        actions:add(button("Cancel", function() send("cancel") end))
    end
    box:add(wibox.widget { nil, nil, actions, layout = wibox.layout.align.horizontal })
    popup.widget = wibox.widget { box, margins = dpi(10), widget = wibox.container.margin }
end

local function remove(path)
    for i, d in ipairs(st.devices) do
        if d.path == path then table.remove(st.devices, i); return i end
    end
end

local function on_line(line)
    local f = {}
    for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
    local ev = f[1]
    if ev == "SCANNING" then
        st.scanning = f[2] == "1"
    elseif ev == "FOUND" then   -- new ones go last, so rows don't move under the pointer
        local at = remove(f[2]) or #st.devices + 1
        table.insert(st.devices, at, { path = f[2], icon = f[3], name = f[4] or "?" })
    elseif ev == "GONE" then
        if not remove(f[2]) then return end
    elseif ev == "CONFIRM" or ev == "CODE" then
        st.view, st.code = ev:lower(), f[2]
    elseif ev == "FAIL" then
        st.view, st.err = "list", f[2]
    elseif ev == "DONE" then
        naughty.notification { title = "Bluetooth", timeout = 4,
            text = (f[3] or "Device") .. (f[2] == "1" and " paired and connected"
                or " paired. Connect it from the Bluetooth menu") }
        return M.close()
    end
    -- list changes don't matter (and must not eat clicks) while pairing
    if st.view == "list" or ev == "CONFIRM" or ev == "CODE" then render() end
end

local function start_helper()
    local script = gears.filesystem.get_configuration_dir() .. "bt-pair.py"
    local proc, err = Gio.Subprocess.new({ "python3", script }, { "STDIN_PIPE", "STDOUT_PIPE" })
    if not proc then st.err = tostring(err); return end
    local h = { stdin = proc:get_stdin_pipe(), out = Gio.DataInputStream.new(proc:get_stdout_pipe()) }
    helper = h
    local function read()
        h.out:read_line_async(0, nil, function(stream, res)
            local ok, line = pcall(function() return stream:read_line_finish_utf8(res) end)
            if helper ~= h then return end   -- closed meanwhile
            if not ok or not line then       -- helper died
                helper, st.scanning, st.view = nil, false, "list"
                st.err = st.err or "Bluetooth helper stopped"
                return render()
            end
            local fine, e = pcall(on_line, line)
            if not fine then gears.debug.print_warning("btpair: " .. tostring(e)) end
            if helper == h then read() end
        end)
    end
    read()
end

function M.rescan()
    st.err, st.scanning, st.devices = nil, true, helper and st.devices or {}
    if not helper then start_helper() end
    send("scan")
    render()
end

function M.close()
    local h = helper
    helper = nil
    if h then pcall(function() h.stdin:close() end) end   -- EOF: helper exits
    if popup then popup.visible = false end
end

function M.is_open() return popup ~= nil and popup.visible == true end

function M.open()
    if M.is_open() then return end
    if not popup then
        popup = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false, bg = beautiful.bg_normal,
            border_width = dpi(2), border_color = P.accent, shape = ui.rounded(dpi(8)),
        }
        require("escclose").register(popup, M.close)
        ui.on_accent(function(col) popup.border_color = col end)
        ui.track(popup, "bluetooth")
        awesome.connect_signal("exit", M.close)
    end
    st = { view = "list", devices = {}, scanning = false }
    M.rescan()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = WIDTH + 2 * dpi(10) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min(mc.x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    popup.visible = true
end

M._state = function() return st end   -- tests

return M
