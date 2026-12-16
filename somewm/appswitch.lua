-- Win+Tab window switcher with an icon overlay (GNOME-style).
--   require("appswitch").setup { modkey = "Mod4" }
-- Hold Win, Tab / Shift+Tab (or Left/Right) moves the selection through the
-- windows of the current workspace (same set and order as the bottom
-- tasklist) and focuses each one right away, like Alt+Tab; releasing Win
-- keeps it. A minimized window is shown only while selected. Esc puts
-- everything back, Enter commits, mouse hover selects and click switches.
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi
local ui        = require("ui")
local C         = ui.C
local mousewarp = require("mousewarp")

local M = { switching = false }   -- switching: hover must not focus (rc.lua)

local ICON  = dpi(64)
local TILE  = dpi(96)
local list, idx, tiles = {}, 1, {}
local cancelled, active = false, false
local grabber
local origin, stacking, restored   -- focus / stacking at start; window un-minimized by the preview
local pointer                      -- pointer position at start

-- One line, ellipsized: a textbox only ellipsizes when its height is capped,
-- otherwise a long title wraps and the overlay grows. Width follows the icon row.
local title = wibox.widget { widget = wibox.widget.textbox, halign = "center",
    ellipsize = "end" }
local function line_height()
    local probe = wibox.widget.textbox("Xg")
    local _, h = probe:get_preferred_size(awful.screen.focused())
    return h
end
-- A title that doesn't fit runs as a back-and-forth ticker instead.
-- The stock waiting_* step functions pause for 1/5 of a cycle, which grows
-- with the title length (several seconds for long ones). This one pauses a
-- fixed PAUSE at each end and eases over the distance at `speed` px/s.
local PAUSE = 0.6
local function quick_back_and_forth(elapsed, size, visible, speed)
    local d = math.max(size - visible, 0)
    if d == 0 then return 0 end
    local move = d / speed
    local t = elapsed % (2 * (PAUSE + move))
    local function ease(x) return x < 0.5 and 2 * x * x or 1 - 2 * (1 - x) * (1 - x) end
    if t < PAUSE then return 0 end
    t = t - PAUSE
    if t < move then return d * ease(t / move) end
    t = t - move
    if t < PAUSE then return d end
    return d * (1 - ease((t - PAUSE) / move))
end
local run_text = wibox.widget { widget = wibox.widget.textbox, ellipsize = "none" }
local runner = wibox.widget {
    run_text,
    layout        = wibox.container.scroll.horizontal,
    step_function = quick_back_and_forth,
    speed         = 60,
    extra_space   = dpi(20),
}
local title_box = wibox.widget { title, strategy = "exact", widget = wibox.container.constraint }
local row = wibox.widget { layout = wibox.layout.fixed.horizontal, spacing = dpi(8) }
-- Icons centred across the overlay's width (the title can be wider than the row).
local row_box = wibox.widget {
    { row, halign = "center", widget = wibox.container.place },
    strategy = "exact", widget = wibox.container.constraint,
}

local popup = awful.popup {
    widget = {
        { row_box, { title_box, top = dpi(10), widget = wibox.container.margin },
          layout = wibox.layout.fixed.vertical },
        margins = dpi(16),
        widget  = wibox.container.margin,
    },
    bg           = C.bg,
    border_width = dpi(1),
    border_color = C.accent,
    shape        = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(16)) end,
    ontop        = true,
    visible      = false,
    placement    = awful.placement.centered,
}
popup._esc_ignore = true   -- our keygrabber eats Esc itself (escclose.lua)
ui.on_accent(function(color) popup.border_color = color end)

local function workspace_windows()
    local s, out = awful.screen.focused(), {}
    for _, c in ipairs(client.get(s)) do
        if c.valid and not c.skip_taskbar and awful.widget.tasklist.filter.currenttags(c, s) then
            out[#out + 1] = c
        end
    end
    return out
end

-- Focus the selected window now, before Win is released. The pointer follows
-- (mousewarp.lua), except when the mouse itself picked the icon.
local function preview(hover)
    local c = list[idx]
    if not (active and c and c.valid) then return end
    local old = restored
    if c ~= old then restored = nil end
    if c.minimized then c.minimized = false; restored = c end
    if c ~= client.focus then c:activate { raise = true, context = hover and "mouse_enter" or "win_tab" } end
    -- after the new one has focus, so autofocus has nothing to pick
    if old and old ~= c and old.valid then old.minimized = true end
end

-- Esc: same focus, stacking and minimized windows as before the switch.
local function revert()
    if restored and restored.valid then restored.minimized = true end
    for i = #stacking, 1, -1 do   -- bottom -> top
        if stacking[i].valid then stacking[i]:raise() end
    end
    if origin and origin.valid then origin:activate { context = "win_tab" } end
end

local function render_selection()
    for i, t in ipairs(tiles) do
        local sel = i == idx
        t.bg = sel and C.bg1 or "#00000000"
        t.border_color = sel and C.accent or "#00000000"
    end
    local c = list[idx]
    local markup = c and c.valid and string.format('<span foreground="%s">%s</span>', C.fg,
        gears.string.xml_escape(c.name or c.class or "")) or ""
    title.markup, run_text.markup = markup, markup
    local natural = select(1, run_text:get_preferred_size(awful.screen.focused()))
    if natural > (title_box.width or 0) then
        title_box.widget = runner
        runner:reset_scrolling()
        runner:continue()
    else
        runner:pause()
        title_box.widget = title
    end
end

local function pick(i, hover)
    if not active or #list == 0 then return end
    idx = (i - 1) % #list + 1
    render_selection()
    preview(hover)
end

local function commit(i)
    if i and i ~= idx then pick(i) end
    cancelled = false
    grabber:stop()
end

-- Pointer still (within a few px) where it was at start or where a warp put it.
local function parked()
    local p = mouse.coords()
    for _, q in pairs { pointer or false, mousewarp.last or false } do
        if q and math.abs(p.x - q.x) < 10 and math.abs(p.y - q.y) < 10 then return true end
    end
    return false
end

local function build_tiles()
    row:reset()
    tiles = {}
    for i, c in ipairs(list) do
        local icon = awful.widget.clienticon(c)
        icon.forced_width, icon.forced_height = ICON, ICON
        local tile = wibox.widget {
            { icon, halign = "center", valign = "center", widget = wibox.container.place },
            forced_width  = TILE,
            forced_height = TILE,
            shape         = function(cr, w, h) gears.shape.rounded_rect(cr, w, h, dpi(12)) end,
            border_width  = dpi(2),
            widget        = wibox.container.background,
        }
        if c.minimized then tile.opacity = 0.5 end
        tile:connect_signal("mouse::enter", function()
            -- not a hover: the overlay opened under a resting pointer, or the
            -- pointer was just moved here to follow the focus
            if i ~= idx and not parked() then pick(i, true) end
        end)
        tile:buttons { awful.button({}, 1, function() commit(i) end) }
        tiles[i] = tile
        row:add(tile)
    end
end

local function mod_held(mod)
    for _, m in ipairs(awesome._active_modifiers or {}) do
        if m == mod then return true end
    end
    return false
end

-- somewm bug: the key repeat armed by the Tab press isn't cancelled when the
-- Tab release goes to the grabber. After a quick tap (Tab up, then Win up) it
-- fires the binding once more ~500ms later, with nothing held: the overlay
-- flashed again and jumped a second time. So never start without the modifier.
function M.require_mod(g, mod)
    local start = g.start
    rawset(g, "start", function(self, ...)
        if not mod_held(mod) then return false end
        return start(self, ...)
    end)
end

function M.setup(args)
    local modkey = (args and args.modkey) or "Mod4"
    -- Watchdog: if the Win release never reaches the grabber, commit as soon
    -- as Win is no longer held (same trick as Alt+Tab in rc.lua).
    local watchdog
    watchdog = gears.timer { timeout = 0.1, callback = function()
        if not active then watchdog:stop(); return end
        if not mod_held(modkey) then grabber:stop() end
    end }

    grabber = awful.keygrabber {
        keybindings = {
            awful.key { modifiers = { modkey }, key = "Tab", on_press = function() pick(idx + 1) end,
                description = "switch windows (icon overlay)", group = "client" },
            awful.key { modifiers = { modkey, "Shift" }, key = "Tab", on_press = function() pick(idx - 1) end,
                description = "switch windows backwards", group = "client" },
        },
        keypressed_callback = function(_, _, key)
            if key == "Escape" then cancelled = true; grabber:stop()
            elseif key == "Return" or key == "KP_Enter" then commit()
            elseif key == "Right" then pick(idx + 1)
            elseif key == "Left" then pick(idx - 1)
            end
        end,
        stop_key           = modkey,
        stop_event         = "release",
        start_callback     = function()
            active, cancelled = true, false
            M.switching, mousewarp.last = true, nil
            awful.client.focus.history.disable_tracking()   -- passed windows don't count as used
            list = workspace_windows()
            origin, restored = client.focus, nil
            stacking = client.get(awful.screen.focused(), true)
            pointer = mouse.coords()
            idx = 1
            for i, c in ipairs(list) do if c == client.focus then idx = i break end end
            build_tiles()
            title_box.height = line_height()
            title_box.width = math.max(dpi(240), #list * TILE + math.max(#list - 1, 0) * dpi(8))
            -- somewm's popup sizes to the text's natural width regardless of
            -- the constraint, so cap the popup itself (content + margins + border)
            popup.maximum_width = title_box.width + 2 * dpi(16) + 2 * dpi(1)
            row_box.width = title_box.width
            render_selection()
            popup.screen = awful.screen.focused()
            popup.visible = #list > 0
            watchdog:again()
        end,
        stop_callback      = function()
            active = false
            watchdog:stop()
            popup.visible = false
            runner:pause()
            if cancelled then revert() end
            list, tiles = {}, {}
            origin, stacking, restored = nil, nil, nil
            row:reset()
            awful.client.focus.history.enable_tracking()
            if client.focus then awful.client.focus.history.add(client.focus) end
            -- The overlay closing (or a window re-minimizing) under the pointer
            -- fires mouse::enter: move the pointer first, then let hover focus again.
            gears.timer.start_new(mousewarp.delay, function()
                if active then return false end   -- next switch already running
                mousewarp.to_focused()
                gears.timer.start_new(mousewarp.delay, function()
                    if not active then M.switching = false end
                    return false
                end)
                return false
            end)
        end,
        export_keybindings = true,
    }
    M.require_mod(grabber, modkey)
end

return M
