-- barwidgets.lua: system metrics + notification center for the top bar.
--
--   local barwidgets = require("barwidgets")
--   barwidgets.setup { terminal = terminal }
--   ... barwidgets.metrics(), barwidgets.clock(s) inside the wibar

local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local naughty   = require("naughty")
local softbreak = require("textutil").softbreak
local weather   = require("weather")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

-- While the clock panel is open: no hover tooltips anywhere. Every tooltip
-- (bar widgets, vpn, systray, ...) is created through awful.tooltip.new, so
-- wrap it once; the wrapper looks the panel state up through a global so it
-- stays correct across awesome.restart() hot-reloads.
do
    local tooltip = require("awful.tooltip")
    _G.somewm_tooltips = _G.somewm_tooltips or setmetatable({}, { __mode = "k" })
    if not tooltip._quiet_wrapped then
        tooltip._quiet_wrapped = true
        local orig_new = tooltip.new
        tooltip.new = function(...)
            local t = orig_new(...)
            _G.somewm_tooltips[t] = true
            t:connect_signal("property::visible", function(self)
                if self.visible and (self._clicked
                        or (_G.somewm_center_open and _G.somewm_center_open())
                        or (_G.somewm_dropdown_open and _G.somewm_dropdown_open())) then
                    self.visible = false
                end
            end)
            return t
        end
    end
    -- Clicking a widget shows its contents, not its tooltip: any button press
    -- on a tooltip's object hides it, and it stays hidden until the pointer
    -- leaves that object. (tooltip.new crushes the class methods into each
    -- tooltip, so wrapping add_to_object here covers every tooltip.)
    if not tooltip._click_wrapped then
        tooltip._click_wrapped = true
        local orig_add = tooltip.add_to_object
        tooltip.add_to_object = function(self, obj)
            orig_add(self, obj)
            obj:connect_signal("button::press", function()
                self._clicked = true
                if self.visible then self.visible = false end
            end)
            obj:connect_signal("mouse::leave", function() self._clicked = nil end)
        end
    end
end

local function hide_all_tooltips()
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
end

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    label = P.dim,   -- gruvbox grey
    value = P.fg,
    warn  = P.yellow,
    high  = P.orange,
    crit  = P.red,
    accent = P.accent,   -- gruvbox bright orange
    bg1   = P.bg1,
}
require("ui").bind(C, "accent")

local cfg = {
    terminal = "xterm",
    -- world clocks in the clock panel: { label, tz database id }
    world_clocks = {
        { "Minsk",      "Europe/Minsk" },
        { "Warsaw",     "Europe/Warsaw" },
        { "California", "America/Los_Angeles" },
    },
}

function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
end

local esc = gears.string.xml_escape

-- CPU / RAM / disk: yellow from 70%, orange from 80%, red from 90%
local function pct_color(p)
    if p >= 90 then return C.crit elseif p >= 80 then return C.high elseif p >= 70 then return C.warn end
    return C.value
end

local read_file = require("ui").read_file

---------------------------------------------------------------------------
-- Metrics (one shared state, any number of widgets)
---------------------------------------------------------------------------
local metrics = {
    cpu = 0, ram = 0, disk = 0,
    ram_used = 0, ram_total = 0, swap_used = 0, swap_total = 0, disk_used = "?", disk_size = "?", disk_avail = "?",
    widgets = setmetatable({}, { __mode = "k" }),   -- weak: unplugged screens
}
local last_idle, last_total
local gpuwatch = require("gpuwatch")
local function sample_gpu() metrics.gpu = gpuwatch.sample() end
local METRICS = { "cpu", "gpu", "ram", "disk" }

local function sample_cpu()
    local line = (read_file("/proc/stat") or ""):match("^cpu%s+([^\n]+)")
    if not line then return end
    local vals, total = {}, 0
    for n in line:gmatch("%d+") do vals[#vals + 1] = tonumber(n); total = total + tonumber(n) end
    local idle = vals[4] + (vals[5] or 0)   -- idle + iowait
    if last_total and total > last_total then
        metrics.cpu = 100 * (1 - (idle - last_idle) / (total - last_total))
    end
    last_idle, last_total = idle, total
end

local function sample_ram()
    local s = read_file("/proc/meminfo") or ""
    local total = tonumber(s:match("MemTotal:%s+(%d+)"))
    local avail = tonumber(s:match("MemAvailable:%s+(%d+)"))
    if total and avail then
        metrics.ram_total = total / 1048576
        metrics.ram_used  = (total - avail) / 1048576
        metrics.ram = 100 * (total - avail) / total
    end
    local swap_total = tonumber(s:match("SwapTotal:%s+(%d+)"))
    local swap_free  = tonumber(s:match("SwapFree:%s+(%d+)"))
    if swap_total and swap_free then
        metrics.swap_total = swap_total / 1048576
        metrics.swap_used  = (swap_total - swap_free) / 1048576
    end
end

local function sample_disk(done)
    awful.spawn.easy_async({ "df", "-hP", "/" }, function(out)
        local size, used, avail, p = out:match("\n%S+%s+(%S+)%s+(%S+)%s+(%S+)%s+(%d+)%%")
        if p then
            metrics.disk, metrics.disk_size, metrics.disk_used, metrics.disk_avail =
                tonumber(p), size, used, avail
        end
        if done then done() end
    end)
end

local function pct_markup(pct)
    return string.format('<span foreground="%s">%d%%</span>', pct_color(pct), math.floor(pct + 0.5))
end

local function render_metrics()
    for w in pairs(metrics.widgets) do
        w.vals.cpu:set_markup(pct_markup(metrics.cpu))
        w.vals.gpu:set_markup(metrics.gpu and pct_markup(metrics.gpu) or "–")
        w.vals.ram:set_markup(pct_markup(metrics.ram))
        w.vals.disk:set_markup(pct_markup(metrics.disk))
    end
end

local metrics_timer_started = false
local function start_metrics_timers()
    if metrics_timer_started then return end
    metrics_timer_started = true
    sample_cpu(); sample_gpu(); sample_ram()
    gears.timer {
        timeout = 2, autostart = true, call_now = false,
        callback = function() sample_cpu(); sample_gpu(); sample_ram(); render_metrics() end,
    }
    gears.timer {
        timeout = 60, autostart = true, call_now = true,
        callback = function() sample_disk(render_metrics) end,
    }
end

local metric_icons
local function metric_icon(name)
    if not metric_icons then
        metric_icons = {}
        local dir = gears.filesystem.get_configuration_dir() .. "icons/"
        for _, n in ipairs(METRICS) do
            metric_icons[n] = gears.color.recolor_image(
                gears.surface.load_uncached(dir .. n .. ".svg"), C.label)
        end
    end
    return metric_icons[name]
end

function M.metrics()
    local vals, row = {}, { spacing = dpi(10), layout = wibox.layout.fixed.horizontal }
    for _, n in ipairs(METRICS) do
        vals[n] = wibox.widget { widget = wibox.widget.textbox, markup = "…" }
        row[#row + 1] = {
            {
                { image = metric_icon(n), resize = true, widget = wibox.widget.imagebox },
                top = dpi(2), bottom = dpi(2), widget = wibox.container.margin,
            },
            vals[n],
            spacing = dpi(4),
            layout  = wibox.layout.fixed.horizontal,
        }
    end
    local w = wibox.widget {
        {
            row,
            left = dpi(10), right = dpi(10),
            widget = wibox.container.margin,
        },
        shape  = function(cr, wd, h) gears.shape.rounded_rect(cr, wd, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    w.vals = vals
    metrics.widgets[w] = true

    awful.tooltip {
        objects = { w },
        timer_function = function()
            return string.format(
                "CPU   %.1f%%\nGPU   %s\nRAM   %.1f / %.1f GiB\nSWAP  %.1f / %.1f GiB\nDISK  %s used of %s, %s free (/)",
                metrics.cpu, metrics.gpu and string.format("%.0f%%", metrics.gpu) or "n/a",
                metrics.ram_used, metrics.ram_total,
                metrics.swap_used, metrics.swap_total,
                metrics.disk_used, metrics.disk_size, metrics.disk_avail)
        end,
    }
    w:buttons {
        awful.button({}, 1, function()
            -- your own launch: let the new window past the focus guard
            pcall(function() require("workspaces").note_launch("foot") end)
            awful.spawn({ cfg.terminal, "-e", "htop" })
        end),
    }

    start_metrics_timers()
    render_metrics()
    return w
end

---------------------------------------------------------------------------
-- Notification center
---------------------------------------------------------------------------
local MAX_HISTORY = 50
local history = {}                       -- newest first
local seen = setmetatable({}, { __mode = "k" })
local unread = 0
local popup
-- live accent change (ui.set_accent): recolour the popup border
require("ui").on_accent(function(col) if popup then popup.border_color = col end end)

-- Only real markup loses its tags; plain text with "<http://...>" keeps it.
local function strip_markup(s)
    s = tostring(s or "")
    if not require("textutil").is_markup(s) then return s end
    s = s:gsub("<[^>]+>", "")
    return s
end

local render_clocks   -- forward decl (defined with M.clock)

local function render_bells()   -- unread dot / DND mark live on the clock
    if render_clocks then render_clocks() end
end

local rebuild_popup   -- forward decl

-- Empty the panel and dismiss live banners (Clear button, Shift+Esc).
local function clear_all()
    history = {}
    naughty.destroy_all_notifications(nil, naughty.notification_closed_reason
        and naughty.notification_closed_reason.dismissed_by_user or nil)
    rebuild_popup()
end

-- Raise the window of the app that sent a notification, launching it when
-- none is open. Also fires the notification's default action first, so apps
-- that still listen (e.g. Slack) can jump to the right conversation.
local ror = require("runorraise")
local lgi = require("lgi")

-- somewm's naughty builds a `run` callback for a notification's "default"
-- action but never stores it on the object, so remember which notifications
-- declared one (preset callback runs synchronously right before "added")
-- and send ActionInvoked ourselves.
local pending_default
do
    local defaults = naughty.config.defaults
    local prev = defaults.callback
    defaults.callback = function(data, appname, rid, icon, title, text, actions, ...)
        pending_default = false
        for i = 1, #(actions or {}), 2 do
            if actions[i] == "default" then pending_default = true end
        end
        if prev then return prev(data, appname, rid, icon, title, text, actions, ...) end
        return true
    end
end

local function invoke_default(entry)
    local n = entry.n
    if not (entry.has_default and n and n.id) then return end
    local bus = lgi.Gio.bus_get_sync(lgi.Gio.BusType.SESSION)
    if bus then
        bus:emit_signal(nil, "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications", "ActionInvoked",
            lgi.GLib.Variant("(us)", { n.id, "default" }))
    end
end

-- Notifications posted from Lua (e.g. claude.lua) can say what a click does
-- instead of run-or-raise by app name: M.set_open_handler(n, fn).
local open_handlers = setmetatable({}, { __mode = "k" })
function M.set_open_handler(n, fn) open_handlers[n] = fn end

local function open_app(entry)
    local handler = entry.n and open_handlers[entry.n]
    if handler then
        gears.timer.delayed_call(handler)
        return
    end
    pcall(invoke_default, entry)
    local pats, seen_p = {}, {}
    local function add(p)
        p = p and tostring(p):lower() or ""
        if p ~= "" and not seen_p[p] then seen_p[p] = true; pats[#pats + 1] = p end
    end
    add(entry.desktop_entry)
    add(entry.app)
    if #pats == 0 then return end
    local launch_id = entry.desktop_entry or entry.app:lower():gsub("%s+", "-")
    -- defer a tick so the panel is gone before focus moves
    gears.timer.delayed_call(function()
        ror.run_or_raise({ "gtk-launch", launch_id }, pats)
    end)
end

local function row(entry, idx)
    local title = esc(softbreak(strip_markup(entry.title)))
    local msg   = esc(softbreak(strip_markup(entry.message)))
    local meta  = esc(strip_markup(entry.app)) .. "  ·  " .. (os.date("%I:%M %p", entry.time):gsub("^0", ""))

    local text = wibox.widget {
        {
            markup = string.format('<b>%s</b>', title ~= "" and title or "(no title)"),
            widget = wibox.widget.textbox,
        },
        msg ~= "" and {
            markup = msg, wrap = "word_char", widget = wibox.widget.textbox,
        } or nil,
        {
            markup = string.format('<span foreground="%s" size="small">%s</span>', C.label, meta),
            widget = wibox.widget.textbox,
        },
        spacing = dpi(2),
        layout  = wibox.layout.fixed.vertical,
    }

    local content = text
    if entry.icon then
        content = wibox.widget {
            {
                image = entry.icon, resize = true,
                forced_width = dpi(32), forced_height = dpi(32),
                valign = "top",
                widget = wibox.widget.imagebox,
            },
            text,
            spacing = dpi(10),
            layout  = wibox.layout.fixed.horizontal,
        }
    end

    local box = wibox.widget {
        { content, margins = dpi(8), widget = wibox.container.margin },
        bg     = C.bg1,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(6)) end,
        widget = wibox.container.background,
    }
    box:buttons {
        -- left click: open the app (run-or-raise) and drop the entry
        awful.button({}, 1, function()
            table.remove(history, idx)
            if popup then popup.visible = false end
            render_bells()
            open_app(entry)
        end),
        -- right click: just dismiss
        awful.button({}, 3, function()
            table.remove(history, idx)
            rebuild_popup()
        end),
    }
    return box
end

local function header_button(label, fn)
    local b = wibox.widget {
        { markup = label, widget = wibox.widget.textbox },
        left = dpi(8), right = dpi(8), top = dpi(1), bottom = dpi(3),   -- 1px up: the font sits low
        widget = wibox.container.margin,
    }
    local bg = wibox.widget {
        b,
        bg     = C.bg1,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(4)) end,
        widget = wibox.container.background,
    }
    bg:buttons { awful.button({}, 1, fn) }
    return bg
end

---------------------------------------------------------------------------
-- Calendar column (GNOME-style: lives in the same panel as notifications)
---------------------------------------------------------------------------
local NOTIF_W, CAL_W = dpi(400), dpi(290)
local cal_offset = 0                     -- months from the current one

local rounded = require("ui").rounded

local function cal_date()
    local now = os.date("*t")
    if cal_offset == 0 then return { year = now.year, month = now.month, day = now.day } end
    local m = now.month - 1 + cal_offset
    -- no day: nothing is highlighted in other months
    return { year = now.year + math.floor(m / 12), month = m % 12 + 1 }
end

local function nav_button(label, fn)
    local w = wibox.widget {
        { markup = label, halign = "center", widget = wibox.widget.textbox },
        forced_width = dpi(24),
        shape  = rounded(dpi(4)),
        widget = wibox.container.background,
    }
    w:connect_signal("mouse::enter", function() w.bg = C.bg1 end)
    w:connect_signal("mouse::leave", function() w.bg = nil end)
    w:buttons { awful.button({}, 1, fn) }
    return w
end

local function cal_embed(widget, flag)
    if flag == "header" then
        widget:set_markup("<b>" .. widget:get_text() .. "</b>")
        return wibox.widget {
            nav_button("‹", function() cal_offset = cal_offset - 1; rebuild_popup() end),
            { widget, halign = "center", widget = wibox.container.place },
            nav_button("›", function() cal_offset = cal_offset + 1; rebuild_popup() end),
            layout = wibox.layout.align.horizontal,
        }
    elseif flag == "month" then
        return widget
    end
    if widget.set_align then widget:set_align("center") end
    local fg, bg, shape
    if flag == "weekday" then
        fg = C.label
    elseif flag == "weeknumber" then
        fg = "#665c54"
    elseif flag == "focus" then
        fg, bg, shape = "#282828", C.accent, rounded(dpi(4))
        widget:set_markup("<b>" .. widget:get_text() .. "</b>")
    end
    return wibox.widget {
        { widget, margins = dpi(3), widget = wibox.container.margin },
        fg = fg, bg = bg, shape = shape,
        widget = wibox.container.background,
    }
end

local function calendar_column()
    local today = wibox.widget {
        {
            markup = string.format('<span foreground="%s">%s</span>', C.label, os.date("%A")),
            widget = wibox.widget.textbox,
        },
        {
            markup = string.format('<span size="x-large"><b>%s</b></span>', os.date("%B %-d %Y")),
            widget = wibox.widget.textbox,
        },
        layout = wibox.layout.fixed.vertical,
    }
    -- click the date to jump back to the current month
    today:buttons { awful.button({}, 1, function() cal_offset = 0; rebuild_popup() end) }

    local cal = wibox.widget {
        date          = cal_date(),
        start_sunday  = false,
        week_numbers  = true,
        long_weekdays = false,
        spacing       = dpi(2),
        font          = beautiful.font,
        fn_embed      = cal_embed,
        widget        = wibox.widget.calendar.month,
    }
    cal:buttons {
        awful.button({}, 4, function() cal_offset = cal_offset - 1; rebuild_popup() end),
        awful.button({}, 5, function() cal_offset = cal_offset + 1; rebuild_popup() end),
    }
    return wibox.widget {
        today, cal,
        spacing      = dpi(10),
        forced_width = CAL_W,
        layout       = wibox.layout.fixed.vertical,
    }
end

---------------------------------------------------------------------------
-- World clocks card
---------------------------------------------------------------------------
local GLib = require("lgi").GLib
local world_rows = setmetatable({}, { __mode = "k" })   -- textbox -> tz

local function world_markup(tz)
    local here = GLib.DateTime.new_now_local()
    local there = GLib.DateTime.new_now(tz)
    local diff = (there:get_utc_offset() - here:get_utc_offset()) / 3600e6
    local off
    if diff == 0 then off = "same"
    else
        off = (diff > 0 and "+" or "−") .. string.format("%g", math.abs(diff)) .. "h"
    end
    local d1, d2 = there:format("%Y%m%d"), here:format("%Y%m%d")
    local day = d1 > d2 and "Tomorrow  " or (d1 < d2 and "Yesterday  " or "")
    return string.format('<span foreground="%s" size="small">%s%s</span>   <b>%s</b>',
        C.label, day, off, there:format("%-I:%M %p"))
end

local function update_world()
    for tb, tz in pairs(world_rows) do tb:set_markup(world_markup(tz)) end
end
gears.timer { timeout = 20, autostart = true, callback = update_world }

local function world_column()
    local col = wibox.widget {
        { markup = "<b>World clocks</b>", widget = wibox.widget.textbox },
        spacing = dpi(6),
        layout  = wibox.layout.fixed.vertical,
    }
    for _, wc in ipairs(cfg.world_clocks) do
        local tz = GLib.TimeZone.new_identifier(wc[2])
        if tz then
            local tb = wibox.widget { widget = wibox.widget.textbox }
            world_rows[tb] = tz
            tb:set_markup(world_markup(tz))
            col:add(wibox.widget {
                { markup = esc(wc[1]), widget = wibox.widget.textbox },
                nil,
                tb,
                layout = wibox.layout.align.horizontal,
            })
        end
    end
    return col
end

-- Height the notification list may take before it scrolls; set from the
-- popup's height on open so the header (DND / Clear) always stays visible.
local list_max_h = dpi(600)
local HEADER_H = dpi(26)

local function notif_column()
    local list = wibox.layout.overflow.vertical()
    list.spacing = dpi(6)
    list.step = dpi(60)
    list.scrollbar_width = dpi(4)
    list.scrollbar_widget = wibox.widget {
        color  = C.label,
        shape  = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(2)) end,
        widget = wibox.widget.separator,
    }
    if #history == 0 then
        list:add(wibox.widget {
            markup = string.format('<span foreground="%s">No notifications</span>', C.label),
            halign = "center",
            widget = wibox.widget.textbox,
        })
    else
        for i, e in ipairs(history) do list:add(row(e, i)) end
    end

    local header = wibox.widget {
        { markup = "<b>Notifications</b>", widget = wibox.widget.textbox },
        nil,
        {
            header_button(naughty.suspended and "DND: on" or "DND: off", function()
                naughty.suspended = not naughty.suspended
                render_bells(); rebuild_popup()
            end),
            header_button("Clear", clear_all),
            spacing = dpi(6),
            layout  = wibox.layout.fixed.horizontal,
        },
        layout = wibox.layout.align.horizontal,
    }

    return wibox.widget {
        { header, forced_height = HEADER_H, widget = wibox.container.background },
        {
            list,
            strategy = "max",
            height   = list_max_h,
            widget   = wibox.container.constraint,
        },
        spacing      = dpi(10),
        forced_width = NOTIF_W,
        layout       = wibox.layout.fixed.vertical,
    }
end

local function card(w)
    return wibox.widget {
        { w, margins = dpi(10), widget = wibox.container.margin },
        bg     = C.bg1,
        shape  = rounded(dpi(6)),
        widget = wibox.container.background,
    }
end

-- Privacy card: what is live (screen share / camera) with its controls.
-- Only present while something is active; sharedetect.lua does detection.
local function privacy_button(label, fn, bg, fg)
    local w = wibox.widget {
        { markup = string.format('<span foreground="%s">%s</span>', fg, label), widget = wibox.widget.textbox },
        left = dpi(8), right = dpi(8), top = dpi(1), bottom = dpi(3),   -- 1px up: the font sits low
        widget = wibox.container.margin,
    }
    local b = wibox.widget { w, bg = bg, shape = rounded(dpi(4)), widget = wibox.container.background }
    b:buttons { awful.button({}, 1, fn) }
    return b
end

local function privacy_row(icon, text, buttons)
    return wibox.widget {
        {
            { image = icon, resize = true, forced_width = dpi(16), forced_height = dpi(16),
              widget = wibox.widget.imagebox },
            valign = "center", widget = wibox.container.place,
        },
        { markup = text, valign = "center", widget = wibox.widget.textbox },
        buttons,
        spacing = dpi(8),
        layout  = wibox.layout.align.horizontal,
    }
end

local function privacy_card()
    local sd = require("sharedetect")
    if not (sd.sharing or sd.camera or sd.mic) then return nil end
    local rows = wibox.widget { spacing = dpi(8), layout = wibox.layout.fixed.vertical }
    rows:add(wibox.widget { markup = "<b>Privacy</b>", widget = wibox.widget.textbox })
    if sd.sharing then
        rows:add(privacy_row(sd.icon("screen-share"), "  Screen is shared",
            privacy_button("Stop sharing", function() sd.stop_sharing() end, C.crit, beautiful.bg_normal)))
    end
    if sd.camera then
        rows:add(privacy_row(sd.icon("cam-on"),
            "  Camera: " .. gears.string.xml_escape(sd.camera_users or "in use"),
            privacy_button("Show app", function()
                if popup then popup.visible = false end
                sd.raise_camera_app()
            end, beautiful.bg_normal, C.value)))
    end
    if sd.mic then
        local muted = require("volume").mic_muted()
        rows:add(privacy_row(muted and sd.icon("osd-mic-off", require("ui").C.dim) or sd.icon("osd-mic"),
            "  Mic: " .. gears.string.xml_escape(sd.mic_users or "in use") .. (muted and " (muted)" or ""),
            wibox.widget {
                privacy_button(muted and "Unmute" or "Mute", function() sd.toggle_mic_mute() end,
                    beautiful.bg_normal, C.value),
                privacy_button("Show app", function()
                    if popup then popup.visible = false end
                    sd.raise_mic_app()
                end, beautiful.bg_normal, C.value),
                spacing = dpi(6), layout = wibox.layout.fixed.horizontal,
            }))
    end
    return card(rows)
end

local function popup_content()
    -- right column; the Privacy card (on top) exists only while something is live
    local right = wibox.widget { spacing = dpi(8), layout = wibox.layout.fixed.vertical }
    local priv = privacy_card()
    if priv then right:add(priv) end
    right:add(card(calendar_column()), card(world_column()), card(weather.card(function()
        popup.visible = false
        weather.open_terminal()
    end)))
    return wibox.widget {
        {
            notif_column(),
            right,
            spacing = dpi(14),
            layout  = wibox.layout.fixed.horizontal,
        },
        margins = dpi(12),
        widget  = wibox.container.margin,
    }
end
local POPUP_W = NOTIF_W + CAL_W + 2 * dpi(10) + dpi(14) + 2 * dpi(12)

rebuild_popup = function()
    if popup and popup.visible then
        popup.widget = popup_content()
    end
    render_bells()
end
weather.on_update(function() rebuild_popup() end)
-- Privacy card appears / updates / goes away live while the panel is open
awesome.connect_signal("sharedetect::changed", function() rebuild_popup() end)
awesome.connect_signal("sharedetect::camera", function() rebuild_popup() end)
awesome.connect_signal("sharedetect::mic", function() rebuild_popup() end)
awesome.connect_signal("volume::mic_muted", function() rebuild_popup() end)   -- Mute/Unmute label

-- Shift+Esc = the Clear button. Bound only while the panel is visible, so apps
-- keep the key the rest of the time (same idea as plain Esc in escclose.lua).
local clear_key = awful.key({ "Shift" }, "Escape", function() clear_all() end,
    { description = "clear all notifications (panel open)", group = "somewm" })
local clear_armed = false
local function refresh_clear_key()
    local want = popup.visible
    if want == clear_armed then return end
    clear_armed = want
    if want then awful.keyboard.append_global_keybinding(clear_key)
    else awful.keyboard.remove_global_keybinding(clear_key) end
end

local function toggle_popup(s)
    if not popup then
        popup = awful.popup {
            widget        = wibox.widget.textbox(),
            ontop         = true,
            visible       = false,
            maximum_width = POPUP_W,
            minimum_width = POPUP_W,
            maximum_height = dpi(700),
            bg            = beautiful.bg_normal,
            border_width  = dpi(2),
            border_color  = C.accent,
            shape         = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(8)) end,
        }
        popup:connect_signal("mouse::leave", function() popup.visible = false end)
        popup:connect_signal("property::visible", function() gears.timer.delayed_call(refresh_clear_key) end)
        require("ui").track(popup, "clock")
    end
    if popup.visible then
        popup.visible = false
        return
    end
    unread = 0
    -- Hide floating banners so they don't cover the panel (they stay in history).
    naughty.destroy_all_notifications(nil, naughty.notification_closed_reason.expired)
    cal_offset = 0
    popup.screen = s
    -- Position explicitly: awful.placement here lands at y=0 over the bar and
    -- ignores the border, pushing the popup past the right edge.
    local wa, bw = s.workarea, popup.border_width or 0
    local width = POPUP_W + 2 * bw
    popup.maximum_height = math.min(dpi(700), wa.height - dpi(12) - 2 * bw)
    -- list gets what is left under margins (2x12), header and its spacing
    list_max_h = popup.maximum_height - 2 * dpi(12) - HEADER_H - dpi(10)
    popup.widget = popup_content()
    popup.x = wa.x + math.floor((wa.width - width) / 2)   -- centred, under the clock
    popup.y = wa.y + dpi(6)
    hide_all_tooltips()
    popup.visible = true
    -- re-verify sharing on open (cheap, one PipeWire query): a missed portal
    -- event must not hide the Privacy card; a change rebuilds the panel
    require("sharedetect").check()
    render_bells()
end

--- Is the notifications + calendar panel open? (banners/tooltips stay quiet)
function M.center_open()
    return popup ~= nil and popup.visible == true
end
_G.somewm_center_open = M.center_open

function M.toggle_center(s)
    toggle_popup(s or awful.screen.focused())
end

naughty.connect_signal("added", function(n)
    if seen[n] then return end            -- "added" fires again on DND resume
    seen[n] = true
    local had_default = pending_default
    pending_default = nil
    local icon = n.icon
    if type(icon) == "string" then icon = gears.surface.load_silently(icon, false) or nil end
    table.insert(history, 1, {
        title = n.title, message = n.message, app = n.app_name or "",
        time = os.time(), icon = icon or nil,
        n = n, has_default = had_default or false,
        desktop_entry = n.freedesktop_hints and n.freedesktop_hints["desktop-entry"] or nil,
    })
    while #history > MAX_HISTORY do table.remove(history) end
    if not (popup and popup.visible) then unread = unread + 1 end
    rebuild_popup()
end)
naughty.connect_signal("property::suspended", render_bells)

-- GNOME-style clock: time + unread dot / DND mark; left or right click opens
-- the combined notifications + calendar panel (DND toggle lives in the panel).
local clocks = setmetatable({}, { __mode = "k" })   -- weak: unplugged screens

local dot_svg = gears.surface.load_uncached(gears.filesystem.get_configuration_dir() .. "icons/dot.svg")
local dot_cache = {}   -- colour -> tinted surface (accent can change live)
local function dot_image(color)
    dot_cache[color] = dot_cache[color] or gears.color.recolor_image(gears.surface.duplicate_surface(dot_svg), color)
    return dot_cache[color]
end

render_clocks = function()
    for c in pairs(clocks) do
        -- icons, not ⊘ / ● glyphs: those sat off-centre in the font
        c.dnd.visible = naughty.suspended
        c.dot.visible = not naughty.suspended and unread > 0
        if c.dot.visible then c.dot_img.image = dot_image(C.accent) end
    end
end

function M.clock(s, args)
    args = args or {}
    local dot_img = wibox.widget { widget = wibox.widget.imagebox, resize = true,
        forced_width = dpi(8), forced_height = dpi(8) }
    local dot = wibox.widget { dot_img, valign = "center", halign = "center",
        widget = wibox.container.place, visible = false }
    local dnd = wibox.widget {
        {
            image = gears.color.recolor_image(gears.surface.load_uncached(
                gears.filesystem.get_configuration_dir() .. "icons/dnd.svg"), C.label),
            resize = true, forced_width = dpi(13), forced_height = dpi(13),
            widget = wibox.widget.imagebox,
        },
        valign = "center", halign = "center",
        widget = wibox.container.place,
        visible = false,
    }
    -- weather: emoji and temperature in separate textboxes (emoji colour bug)
    local wx_icon = wibox.widget { widget = wibox.widget.textbox, visible = false }
    local wx_temp = wibox.widget { widget = wibox.widget.textbox, visible = false }
    -- two click areas side by side: weather | time and indicators
    local wx = wibox.widget {
        {
            wx_icon, wx_temp,
            spacing = dpi(3),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(8), right = dpi(4), visible = false, widget = wibox.container.margin,
    }
    local time = wibox.widget {
        {
            { format = args.format or "%a %b %d  %-I:%M %p", widget = wibox.widget.textclock },
            dot, dnd,
            require("sharedetect").widget(),   -- red screen-share / camera icons
            spacing = dpi(9),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(5), right = dpi(8), widget = wibox.container.margin,
    }
    local w = wibox.widget {
        { wx, time, layout = wibox.layout.fixed.horizontal },
        shape  = rounded(dpi(4)),
        widget = wibox.container.background,
    }
    w.dot, w.dot_img, w.dnd = dot, dot_img, dnd
    clocks[w] = true
    local function render_weather()
        local cur = weather.current()
        wx.visible, wx_icon.visible, wx_temp.visible = cur ~= nil, cur ~= nil, cur ~= nil
        if not cur then return end
        wx_icon:set_markup(string.format('<span font="Noto Color Emoji 9">%s</span>', cur.icon))
        wx_temp:set_markup(string.format('%d°C', cur.temp))
    end
    weather.on_update(render_weather, w)   -- w owns the listener
    render_weather()
    awful.tooltip {
        objects = { w },
        timer_function = function()
            local cur = weather.current()
            return cur and string.format("%s, %d°C — %s", cur.desc, cur.temp, cur.place) or os.date("%A, %B %-d")
        end,
    }
    wx:buttons {
        awful.button({}, 1, weather.open_terminal),
        awful.button({}, 3, function() toggle_popup(s) end),
    }
    time:buttons {
        awful.button({}, 1, function() toggle_popup(s) end),
        awful.button({}, 3, function() toggle_popup(s) end),   -- DND: button in the panel
    }
    render_clocks()
    return w
end

-- Keep the bell icon in sync when other code flips DND.
M.refresh = render_bells

-- Win+D: flip DND; clock mark, open panel and OSD follow.
function M.toggle_dnd()
    naughty.suspended = not naughty.suspended
    render_bells(); rebuild_popup()
    require("osd").dnd(naughty.suspended)
end
M.open_app = open_app   -- exposed for testing / keybindings

-- Banner click: same as clicking the entry in the panel. While the banner is
-- up the notification is still alive, so the app's default action (e.g.
-- Slack jumping to the conversation) is delivered too.
function M.open_notification(n)
    local entry
    for i, e in ipairs(history) do
        if e.n == n then
            entry = table.remove(history, i)
            break
        end
    end
    entry = entry or {
        app = n.app_name or "", n = n, has_default = false,
        desktop_entry = n.freedesktop_hints and n.freedesktop_hints["desktop-entry"] or nil,
    }
    if unread > 0 then unread = unread - 1 end
    open_app(entry)   -- sends ActionInvoked (if declared) + run-or-raise
    if not n._private.is_destroyed then
        n:destroy(naughty.notification_closed_reason.dismissed_by_user)
    end
    rebuild_popup()
end

return M
