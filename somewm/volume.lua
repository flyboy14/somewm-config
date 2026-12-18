-- Volume icon for the top bar (next to Wi-Fi / Bluetooth).
--   local volume = require("volume")
--   volume.setup { mixer = "pwvucontrol" }
--   volume.widget()
-- State from pactl (pipewire-pulse); updates are event-driven via
-- `pactl subscribe` (no polling). Changes go through osd.volume so the
-- OSD shows exactly like the media keys.
--   click icon     mute toggle
--   click number   mixer (pwvucontrol) raised on top, pulled to this workspace
--   click mic      (shown only while the mic is muted) unmute mic
--   right click    menu: output / input devices, mic mute, mixer
--   scroll         ±scroll_step% per scroll_events wheel events (OSD)
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi
local osd       = require("osd")

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    fg  = P.fg,
    dim = P.dim,
    red = P.red,
}
local cfg = { mixer = "pwvucontrol", mixer_pats = { "pwvucontrol", "pavucontrol" }, step = 6, scroll_step = 3, scroll_events = 4, max = 1.0, show_percent = true }

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end
local I = {
    high = icon("osd-volume", C.fg),
    low  = icon("volume-low", C.fg),
    zero = icon("volume-zero", C.fg),
    mic_off = icon("osd-mic-off", C.red),
    mute = require("ui").layered_icon(icon_dir, { { "volume-mute-speaker", C.dim }, { "volume-mute-x", C.red } }),
}

local st = { widgets = setmetatable({}, { __mode = "k" }), pct = nil, muted = false, sink = nil, sink_desc = nil,
             mic_muted = false, source_desc = nil, sinks = {}, sources = {} }

-- one line per item, tab separated; mono_sink is the filter-chain helper
local STATE_CMD = [[
printf 'DS\t%s\n' "$(pactl get-default-sink)"
printf 'DI\t%s\n' "$(pactl get-default-source)"
pactl -f json list sinks | jq -r '.[] | select(.name != "mono_sink") |
  ["S", .name, .description, (.mute|tostring), ((.volume|to_entries[0].value.value_percent) // "0%")] | @tsv'
pactl -f json list sources | jq -r '.[] | select((.monitor_source // "") == "" and (.name|test("\\.monitor$")|not)) |
  ["I", .name, .description, (.mute|tostring)] | @tsv'
]]

local function captured()
    local ok, sd = pcall(require, "sharedetect")
    return ok and sd.mic or false
end

local function render()
    local img, txt
    if st.pct == nil then img, txt = I.zero, ""
    elseif st.muted then img, txt = I.mute, st.pct .. "%"
    elseif st.pct == 0 then img, txt = I.zero, "0%"
    elseif st.pct < 34 then img, txt = I.low, st.pct .. "%"
    else img, txt = I.high, st.pct .. "%" end
    for w in pairs(st.widgets) do
        w.img.image = img
        w.txt.markup = cfg.show_percent and txt ~= ""
            and string.format('<span foreground="%s">%s</span>', st.muted and C.dim or C.fg, txt) or ""
        w.txt.visible = cfg.show_percent and txt ~= ""
        -- muted mic: red mark here only while no app captures it; while one
        -- does, the clock's grey crossed mic (sharedetect.lua) shows it instead
        w.mic.visible = st.mic_muted and st.source_desc ~= nil and not captured()
    end
end

function M.refresh()
    local gen = osd.volume_gen()   -- -1 while an OSD volume change is being applied
    awful.spawn.easy_async_with_shell(STATE_CMD, function(out)
        local def_sink, def_src
        local sinks, sources = {}, {}
        for line in out:gmatch("[^\n]+") do
            local f = {}
            for field in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = field end
            if f[1] == "DS" then def_sink = f[2]
            elseif f[1] == "DI" then def_src = f[2]
            elseif f[1] == "S" then
                sinks[#sinks + 1] = { name = f[2], desc = f[3], muted = f[4] == "true",
                    pct = tonumber((f[5] or ""):match("%d+")) or 0 }
            elseif f[1] == "I" then
                sources[#sources + 1] = { name = f[2], desc = f[3], muted = f[4] == "true" }
            end
        end
        st.sinks, st.sources = sinks, sources
        st.pct, st.sink, st.sink_desc = nil, def_sink, nil
        for _, s in ipairs(sinks) do
            if s.name == def_sink then st.pct, st.muted, st.sink_desc = s.pct, s.muted, s.desc end
        end
        -- a read that raced an OSD change is stale: keep the OSD's target;
        -- otherwise hand the real state to the OSD cache
        if st.pct ~= nil then
            if gen == -1 or gen ~= osd.volume_gen() then
                st.pct, st.muted = osd.volume_state()
            else
                osd.note_volume(st.pct, st.muted)
            end
        end
        local was_muted = st.mic_muted
        st.mic_muted, st.source_desc = false, nil
        for _, s in ipairs(sources) do
            if s.name == def_src then st.mic_muted, st.source_desc = s.muted, s.desc end
        end
        -- the clock's mic-in-use icon shows muted state too (sharedetect.lua)
        if st.mic_muted ~= was_muted then awesome.emit_signal("volume::mic_muted", st.mic_muted) end
        render()
    end)
end

local function change(delta) osd.volume_step(delta, cfg.max) end
function M.up()   change(cfg.step) end
function M.down() change(-cfg.step) end
-- Scrolling: a touchpad swipe sends ~30-40 wheel events, so one volume step
-- (scroll_step %) needs scroll_events events in the same direction. The count
-- resets on a direction change or after 1s without scrolling; the first
-- event of a new gesture steps at once.
local GLib = require("lgi").GLib
local acc, acc_dir, acc_at = 0, 0, 0
local function scroll(dir)
    local now = GLib.get_monotonic_time() / 1e6
    -- a new gesture steps on its first event (no wind-up before anything moves)
    if dir ~= acc_dir or now - acc_at > 1 then acc, acc_dir = cfg.scroll_events - 1, dir end
    acc_at, acc = now, acc + 1
    if acc < cfg.scroll_events then return end
    acc = 0
    change(dir > 0 and cfg.scroll_step or -cfg.scroll_step)
end
local function scroll_up()   scroll(1) end
local function scroll_down() scroll(-1) end
function M.toggle_mute() osd.volume_mute_toggle() end
function M.mic_muted() return st.mic_muted end   -- for the clock panel's Privacy card
function M.toggle_mic() osd.mic("pactl set-source-mute @DEFAULT_SOURCE@ toggle") end
-- run-or-raise: an open mixer is pulled to the current workspace and raised;
-- note_launch (inside run_or_raise) lets a fresh one take focus past the guard
function M.mixer()
    require("runorraise").run_or_raise(cfg.mixer, cfg.mixer_pats, true)
end

-- short labels: drop the "Raptor Lake-P/U/H cAVS" style card prefix noise
local function short(desc)
    return (desc or "?"):gsub("^Raptor Lake%S* cAVS ", ""):gsub(" Analog Stereo$", "")
end

local menu
local function show_menu()
    if menu and menu.wibox.visible then menu:hide(); menu = nil; return end
    local items = {
        { (st.muted and "Unmute" or "Mute") .. " output", M.toggle_mute },
        { (st.mic_muted and "Unmute" or "Mute") .. " microphone", M.toggle_mic },
    }
    local outs, ins = {}, {}
    for _, s in ipairs(st.sinks) do
        outs[#outs + 1] = { (s.name == st.sink and "●  " or "○  ") .. short(s.desc) ..
            string.format("  %d%%", s.pct), function()
                awful.spawn.easy_async({ "pactl", "set-default-sink", s.name }, function() M.refresh() end)
            end }
    end
    for _, s in ipairs(st.sources) do
        local cur = s.desc == st.source_desc
        ins[#ins + 1] = { (cur and "●  " or "○  ") .. short(s.desc) .. (s.muted and "  (muted)" or ""),
            function()
                awful.spawn.easy_async({ "pactl", "set-default-source", s.name }, function() M.refresh() end)
            end }
    end
    items[#items + 1] = { "Output", outs }
    items[#items + 1] = { "Input", ins }
    items[#items + 1] = { "Sound settings…", M.mixer }
    menu = require("ui").track(awful.menu { items = items, theme = { width = dpi(300) } }, "volume")
    menu:show()
end
M.menu = show_menu

function M.widget()
    local img = wibox.widget { widget = wibox.widget.imagebox, resize = true,
        forced_width = dpi(16), forced_height = dpi(16) }
    local txt = wibox.widget { widget = wibox.widget.textbox, valign = "center" }
    local mic_img = wibox.widget { widget = wibox.widget.imagebox, resize = true, image = I.mic_off,
        forced_width = dpi(16), forced_height = dpi(16) }
    local mic = wibox.widget { mic_img, left = dpi(4), top = dpi(5), bottom = dpi(5), visible = false,
        widget = wibox.container.margin }
    local w = wibox.widget {
        {
            { img, top = dpi(5), bottom = dpi(5), widget = wibox.container.margin },
            txt,
            mic,
            spacing = dpi(3),
            layout  = wibox.layout.fixed.horizontal,
        },
        left = dpi(3), right = dpi(3),
        widget = wibox.container.margin,
    }
    w.img, w.txt, w.mic = img, txt, mic
    st.widgets[w] = true
    -- left click differs per part, so it lives on the children
    img:buttons { awful.button({}, 1, M.toggle_mute) }
    txt:buttons { awful.button({}, 1, M.mixer) }
    mic:buttons { awful.button({}, 1, M.toggle_mic) }
    w:buttons {
        awful.button({}, 3, show_menu),
        awful.button({}, 4, scroll_up),
        awful.button({}, 5, scroll_down),
    }
    awful.tooltip {
        objects = { w },
        timer_function = function()
            if st.pct == nil then return "No audio output" end
            return string.format("Output  %s\nVolume  %d%%%s\nMic     %s%s",
                short(st.sink_desc), st.pct, st.muted and "  (muted)" or "",
                short(st.source_desc), st.mic_muted and "  (muted)" or "")
        end,
    }
    render()
    return w
end

------------------------------------------------------------------ events
local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if started then return end
    started = true
    awesome.connect_signal("sharedetect::mic", function() render() end)
    -- OSD volume change: show it on the bar at once (the pactl read follows)
    awesome.connect_signal("osd::volume", function(pct, muted)
        if st.pct == nil then return end
        st.pct, st.muted = pct, muted
        render()
    end)

    local pending = gears.timer { timeout = 0.15, single_shot = true, callback = M.refresh }
    local pid, dying
    local function subscribe()
        if dying then return end
        pid = awful.spawn.with_line_callback({ "pactl", "subscribe" }, {
            stdout = function(line)
                if line:find(" on sink") or line:find(" on source") or line:find(" on server") then
                    pending:again()
                end
            end,
            exit = function()
                pid = nil
                if dying then return end
                -- pipewire-pulse restarted (or not up yet): retry
                gears.timer.start_new(3, function() subscribe(); M.refresh(); return false end)
            end,
        })
        if type(pid) ~= "number" then pid = nil end
    end
    subscribe()
    -- hot reload (awesome.restart) emits "exit": don't leak the subscriber
    awesome.connect_signal("exit", function()
        dying = true
        if pid then awesome.kill(pid, 15) end
    end)
    M.refresh()
end

return M
