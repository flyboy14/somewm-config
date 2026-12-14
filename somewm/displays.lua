-- displays.lua: external / multiple display control (GNOME-style).
--   * bar icon, shown while 2+ displays are connected; click → panel:
--       mode       Join · Mirror · External only · Built-in only
--       position   external Left / Right / Above / Below the built-in (Join)
--       per output on/off, resolution, refresh rate, scale, rotation
--   * every risky change asks "Keep these display settings?" and reverts
--     after cfg.confirm_secs (a blank projector can't strand you)
--   * settings are remembered: per display (mode/scale/rotation, keyed by
--     make|model|serial) and per set of connected displays (mode + position);
--     re-applied on hotplug and on config reload
--   * unplugging the last enabled display re-enables the built-in one
--   * displays.cycle() = GNOME Super+P style switcher (press again to move,
--     applied 1s after the last press)
--   * Mirror uses wl-mirror (only offered when it is installed)
-- Store: ~/.cache/somewm/displays (Lua table literal).
--   local displays = require("displays")
--   displays.widget(wrap)  -- wrap(w) → outer widget (hidden with the icon)
local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local ui        = require("ui")
local dpi       = beautiful.xresources.apply_dpi

local M = {}
local P = ui.C
local cfg = {
    confirm_secs = 15,
    scales       = { 1, 1.15, 1.25, 1.5, 1.75, 2 },
    mirror_cmd   = "wl-mirror",
    builtin      = { "^eDP", "^LVDS", "^DSI" },
}
local STORE = gears.filesystem.get_cache_dir() .. "displays"

local icon_dir = gears.filesystem.get_configuration_dir() .. "icons/"
local function icon(name, color)
    return gears.color.recolor_image(gears.surface.load_uncached(icon_dir .. name .. ".svg"), color)
end
local function esc(s) return gears.string.xml_escape(tostring(s or "")) end
local function span(color, text, extra)
    return string.format('<span foreground="%s"%s>%s</span>', color, extra or "", text)
end

-- ------------------------------------------------------------- persistence
local store = { outputs = {}, sets = {} }

local function serialize(v, ind)
    ind = ind or ""
    local t = type(v)
    if t == "table" then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local out = { "{\n" }
        for _, k in ipairs(keys) do
            local ks = type(k) == "number" and ("[" .. k .. "]") or ("[" .. string.format("%q", k) .. "]")
            out[#out + 1] = ind .. "  " .. ks .. " = " .. serialize(v[k], ind .. "  ") .. ",\n"
        end
        out[#out + 1] = ind .. "}"
        return table.concat(out)
    elseif t == "string" then
        return string.format("%q", v)
    else
        return tostring(v)
    end
end

local function load_store()
    local f = loadfile(STORE)
    if not f then return end
    local ok, t = pcall(f)
    if ok and type(t) == "table" then
        store = t
        store.outputs = store.outputs or {}
        store.sets = store.sets or {}
    end
end

local function save_store()
    local f = io.open(STORE, "w")
    if not f then return end
    f:write("return " .. serialize(store) .. "\n")
    f:close()
end

-- ------------------------------------------------------------------ model
local function get(o, k)
    local ok, v = pcall(function() return o[k] end)
    if ok then return v end
end

local function is_builtin(o)
    for _, p in ipairs(cfg.builtin) do
        if (o.name or ""):match(p) then return true end
    end
    return false
end

-- valid physical outputs, built-in first
local function list()
    local t = {}
    for o in output do
        if o.valid and (cfg.include_virtual or not get(o, "virtual")) then t[#t + 1] = o end
    end
    table.sort(t, function(a, b)
        local ba, bb = is_builtin(a), is_builtin(b)
        if ba ~= bb then return ba end
        return a.name < b.name
    end)
    return t
end

local function split()
    local b, ext = nil, {}
    for _, o in ipairs(list()) do
        if is_builtin(o) and not b then b = o else ext[#ext + 1] = o end
    end
    return b, ext
end

local function ident(o)
    local id = table.concat({ get(o, "make") or "", get(o, "model") or "", get(o, "serial") or "" }, "|")
    return id ~= "||" and id or o.name
end

local function setkey()
    local ids = {}
    for _, o in ipairs(list()) do ids[#ids + 1] = ident(o) end
    table.sort(ids)
    return table.concat(ids, " + ")
end

local function label(o)
    if is_builtin(o) then return "Built-in display" end
    local m = get(o, "model")
    if m and m ~= "" and not m:match("^0x") then
        local mk = get(o, "make") or ""
        return (mk ~= "" and (mk .. " ") or "") .. m
    end
    return get(o, "description") or o.name
end

local function cur_mode(o)
    local m = get(o, "current_mode")
    if type(m) == "table" and m.width then return { width = m.width, height = m.height, refresh = m.refresh } end
end

local function hz(r)
    local v = (r or 0) / 1000
    if math.abs(v - math.floor(v + 0.5)) < 0.05 then return string.format("%d", math.floor(v + 0.5)) end
    return string.format("%.2f", v)
end

-- logical size in layout coordinates (scale + rotation applied)
local function size(o)
    local m = cur_mode(o)
    if not m then   -- no mode info (virtual/headless): use the screen's own size
        local sc = get(o, "screen")
        if sc and sc.valid ~= false then return sc.geometry.width, sc.geometry.height end
        return 0, 0
    end
    local s = get(o, "scale") or 1
    local w, h = m.width / s, m.height / s
    if (get(o, "transform") or 0) % 2 == 1 then w, h = h, w end
    return math.floor(w + 0.5), math.floor(h + 0.5)
end

local function pos(o)
    local p = get(o, "position") or {}
    return p.x or 0, p.y or 0
end

-- ---------------------------------------------------------------- mirror
local mirror_avail
local function have_mirror()
    if mirror_avail == nil then
        mirror_avail = false
        for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
            local f = io.open(dir .. "/" .. cfg.mirror_cmd, "r")
            if f then f:close(); mirror_avail = true; break end
        end
    end
    return mirror_avail
end

local function is_mirror_client(c)
    local cls = (c.class or "") .. " " .. (c.instance or "")
    return cls:find("wl_mirror", 1, true) or cls:find("wl-mirror", 1, true)
end

local function mirror_running()
    for _, c in ipairs(client.get()) do
        if is_mirror_client(c) then return true end
    end
    return false
end

local mirror_target   -- output name the mirror window goes fullscreen on

local function stop_mirror()
    for _, c in ipairs(client.get()) do
        if is_mirror_client(c) then c:kill() end
    end
end

local function start_mirror()
    local b, ext = split()
    local target
    for _, o in ipairs(ext) do if o.enabled then target = o; break end end
    if not (b and b.enabled and target and have_mirror()) then return end
    mirror_target = target.name
    awful.spawn({ cfg.mirror_cmd, "--fullscreen-output", target.name, b.name })
end

-- the mirror window: fullscreen on the target, on every workspace, no tab
client.connect_signal("request::manage", function(c)
    if not is_mirror_client(c) then return end
    local o = mirror_target and output.get_by_name(mirror_target)
    if o and o.valid and o.screen then c.screen = o.screen end
    c.sticky, c.skip_taskbar, c.ontop = true, true, false
    c.fullscreen = true
end)

-- ---------------------------------------------------------- state & layout
-- current mode, derived from the outputs
local function detect()
    local b, ext = split()
    local any_ext = false
    for _, o in ipairs(ext) do if o.enabled then any_ext = true end end
    local side = "right"
    if b and b.enabled and any_ext then
        local bx, by = pos(b)
        local bw, bh = size(b)
        for _, o in ipairs(ext) do
            if o.enabled then
                local x, y = pos(o)
                local w, h = size(o)
                if x >= bx + bw then side = "right"
                elseif x + w <= bx then side = "left"
                elseif y + h <= by then side = "above"
                else side = "below" end
                break
            end
        end
    end
    local preset
    if not any_ext then preset = "builtin"
    elseif b and not b.enabled then preset = "external"
    elseif mirror_running() then preset = "mirror"
    else preset = "join" end
    return preset, side
end

local function set_position(o, x, y)
    local cx, cy = pos(o)
    if cx ~= x or cy ~= y then o.position = { x = x, y = y } end
end

-- place enabled outputs: built-in at the origin, externals on `side`
local function relayout(side)
    side = side or "right"
    local outs = {}
    for _, o in ipairs(list()) do if o.enabled then outs[#outs + 1] = o end end
    if #outs == 0 then return end
    local first = outs[1]
    local bw, bh = size(first)
    local at = { [first] = { 0, 0 } }
    local r, l, a, d = bw, 0, 0, bh
    for i = 2, #outs do
        local o = outs[i]
        local w, h = size(o)
        if side == "left" then l = l - w; at[o] = { l, 0 }
        elseif side == "above" then a = a - h; at[o] = { math.floor((bw - w) / 2), a }
        elseif side == "below" then at[o] = { math.floor((bw - w) / 2), d }; d = d + h
        else at[o] = { r, 0 }; r = r + w end
    end
    local minx, miny = 0, 0
    for _, p in pairs(at) do minx = math.min(minx, p[1]); miny = math.min(miny, p[2]) end
    for o, p in pairs(at) do set_position(o, p[1] - minx, p[2] - miny) end
end

local function same_mode(a, b)
    return a and b and a.width == b.width and a.height == b.height
        and (not b.refresh or not a.refresh or a.refresh == b.refresh)
end

-- re-apply this display's remembered mode / scale / rotation
local function restore_output(o)
    local s = store.outputs[ident(o)]
    if not (s and o.enabled) then return end
    if s.mode and not same_mode(cur_mode(o), s.mode) then pcall(function() o.mode = s.mode end) end
    if s.scale and math.abs((get(o, "scale") or 1) - s.scale) > 0.001 then pcall(function() o.scale = s.scale end) end
    if s.transform and get(o, "transform") ~= s.transform then pcall(function() o.transform = s.transform end) end
end

local function set_enabled(o, on)
    if o.enabled ~= on then o.enabled = on end
    if on then restore_output(o) end
end

-- apply a mode: join | mirror | external | builtin
local function apply_preset(preset, side)
    local b, ext = split()
    if #ext == 0 then preset = "builtin" end
    if preset ~= "mirror" then stop_mirror() end
    if preset == "external" and b then
        for _, o in ipairs(ext) do set_enabled(o, true) end
        set_enabled(b, false)
    elseif preset == "builtin" and b then
        set_enabled(b, true)
        for _, o in ipairs(ext) do set_enabled(o, false) end
    else
        for _, o in ipairs(list()) do set_enabled(o, true) end
    end
    relayout(side)
    if preset == "mirror" and not mirror_running() then start_mirror() end
end

-- full snapshot / restore, for "Revert"
local function snapshot()
    local s = { mirror = mirror_running(), outs = {} }
    for _, o in ipairs(list()) do
        local x, y = pos(o)
        s.outs[#s.outs + 1] = { name = o.name, enabled = o.enabled, mode = cur_mode(o),
            scale = get(o, "scale"), transform = get(o, "transform"), x = x, y = y }
    end
    return s
end

local function restore_snapshot(s)
    local function each(fn)
        for _, e in ipairs(s.outs) do
            local o = output.get_by_name(e.name)
            if o and o.valid then fn(o, e) end
        end
    end
    each(function(o, e)   -- enable first, so there's never zero displays
        if e.enabled then
            if not o.enabled then o.enabled = true end
            if e.mode and not same_mode(cur_mode(o), e.mode) then pcall(function() o.mode = e.mode end) end
            if e.scale and get(o, "scale") ~= e.scale then pcall(function() o.scale = e.scale end) end
            if e.transform and get(o, "transform") ~= e.transform then pcall(function() o.transform = e.transform end) end
        end
    end)
    each(function(o, e) if not e.enabled and o.enabled then o.enabled = false end end)
    each(function(o, e) if e.enabled then set_position(o, e.x, e.y) end end)
    if s.mirror and not mirror_running() then start_mirror()
    elseif not s.mirror then stop_mirror() end
end

-- remember the current state (per display + for this set of displays)
local function commit()
    for _, o in ipairs(list()) do
        if o.enabled then
            store.outputs[ident(o)] = { mode = cur_mode(o), scale = get(o, "scale"),
                                        transform = get(o, "transform"), name = label(o) }
        end
    end
    if #list() > 1 then
        local preset, side = detect()
        store.sets[setkey()] = { preset = preset, side = side }
    end
    save_store()
end

-- --------------------------------------------------------------- widgets
local outers = setmetatable({}, { __mode = "k" })
local popup, render_popup
local expanded = {}         -- [output name] = resolution list open
local update

local function refresh_ui()
    local n = #list()
    for w in pairs(outers) do w.visible = n > 1 end
    if popup and popup.visible then
        if n < 2 then popup.visible = false else render_popup() end
    end
end
local ui_timer = gears.timer { timeout = 0.15, single_shot = true, callback = function() refresh_ui() end }
update = function() ui_timer:again() end

-- ---------------------------------------------------------- confirmation
local confirm = {}

local function confirm_close()
    if confirm.timer then confirm.timer:stop() end
    if confirm.popup then confirm.popup.visible = false end
    confirm.snap = nil
end

local function confirm_revert()
    local s = confirm.snap
    confirm_close()
    if s then restore_snapshot(s) end
    update()
end

local function confirm_keep()
    confirm_close()
    commit()
    update()
end

local function button(text, fn, primary)
    local b = wibox.widget {
        { markup = span(primary and P.bg or P.fg, text), halign = "center", widget = wibox.widget.textbox },
        left = dpi(14), right = dpi(14), top = dpi(5), bottom = dpi(5),
        widget = wibox.container.margin,
    }
    local bg = wibox.widget { b, bg = primary and P.accent or P.bg1, shape = ui.rounded(dpi(6)),
                              widget = wibox.container.background }
    bg:connect_signal("mouse::enter", function() bg.bg = primary and P.accent .. "cc" or P.accent .. "55" end)
    bg:connect_signal("mouse::leave", function() bg.bg = primary and P.accent or P.bg1 end)
    bg:buttons(awful.button({}, 1, fn))
    return bg
end

-- built once; the 1 s tick only rewrites the countdown text (rebuilding the
-- widget tree every second could swallow a click on Keep/Revert)
local function confirm_render()
    local text = span(P.dim, string.format("Reverting in %d s", confirm.left), ' size="small"')
    if confirm.countdown then confirm.countdown.markup = text; return end
    confirm.countdown = wibox.widget { markup = text, widget = wibox.widget.textbox }
    confirm.popup.widget = wibox.widget {
        {
            { markup = span(P.fg, "Keep these display settings?"), widget = wibox.widget.textbox },
            confirm.countdown,
            {
                nil, nil,
                { button("Revert", confirm_revert), button("Keep Changes", confirm_keep, true),
                  spacing = dpi(8), layout = wibox.layout.fixed.horizontal },
                layout = wibox.layout.align.horizontal,
            },
            spacing = dpi(8),
            layout  = wibox.layout.fixed.vertical,
        },
        margins = dpi(14), widget = wibox.container.margin,
    }
end

local function ask_keep(snap)
    confirm.snap = confirm.snap or snap   -- several changes → revert to before the first
    confirm.left = cfg.confirm_secs
    if not confirm.popup then
        confirm.popup = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = P.accent,
            shape = ui.rounded(dpi(10)), minimum_width = dpi(300),
        }
        ui.on_accent(function(col) if confirm.popup then confirm.popup.border_color = col end end)
        pcall(function() require("escclose").register(confirm.popup, confirm_revert) end)
        confirm.timer = gears.timer { timeout = 1, callback = function()
            confirm.left = confirm.left - 1
            if confirm.left <= 0 then confirm_revert() else confirm_render() end
        end }
    end
    confirm_render()
    -- the display under the pointer is the one the user is looking at
    gears.timer.start_new(0.4, function()
        if not confirm.snap then return false end
        confirm.popup.screen = awful.screen.focused()
        awful.placement.centered(confirm.popup, { parent = awful.screen.focused() })
        confirm.popup.visible = true
        return false
    end)
    confirm.timer:again()
end

-- run a change; `safe` ones (only the built-in display left on) skip the question
local function change(fn, safe)
    local snap = confirm.snap or snapshot()
    local _, side = detect()
    fn(side)
    update()
    if safe then
        confirm_close()
        commit()
    else
        ask_keep(snap)
    end
end

function M.set_preset(preset, side)
    change(function(cur_side) apply_preset(preset, side or cur_side) end, preset == "builtin")
end

local function relayout_if_joined(side)
    local preset = detect()
    if preset == "join" or preset == "mirror" then relayout(side) end
end

function M.set_mode(o, mode)
    change(function(side) pcall(function() o.mode = mode end); relayout_if_joined(side) end)
end
function M.set_scale(o, s)
    change(function(side) pcall(function() o.scale = s end); relayout_if_joined(side) end)
end
function M.set_transform(o, t)
    change(function(side) pcall(function() o.transform = t end); relayout_if_joined(side) end)
end
function M.set_output_enabled(o, on)
    change(function(side) set_enabled(o, on); relayout(side) end)
end

-- ------------------------------------------------------------------ panel
local ROW_W = dpi(400)
local LABEL_W = dpi(78)

local function chip(text, active, fn, tip)
    local tb = wibox.widget { markup = span((active or fn) and P.fg or P.dim, text),
                              halign = "center", widget = wibox.widget.textbox }
    local w = wibox.widget {
        { tb, left = dpi(8), right = dpi(8), top = dpi(3), bottom = dpi(3), widget = wibox.container.margin },
        bg = P.bg1, shape = ui.rounded(dpi(5)),
        -- chosen entry = outlined in the border colour (same width on all chips: no jump)
        border_width = dpi(2), border_color = active and P.border or "#00000000",
        widget = wibox.container.background,
    }
    if fn and not active then
        w:connect_signal("mouse::enter", function() w.bg = P.accent .. "55" end)
        w:connect_signal("mouse::leave", function() w.bg = P.bg1 end)
        w:buttons(awful.button({}, 1, fn))
    end
    if tip then awful.tooltip { objects = { w }, text = tip } end
    return w
end

-- chips wrapped into rows that fit next to the label
local function chip_rows(chips, per_row)
    local col = { spacing = dpi(4), layout = wibox.layout.fixed.vertical }
    local r
    for i, c in ipairs(chips) do
        if (i - 1) % per_row == 0 then
            r = { spacing = dpi(4), layout = wibox.layout.fixed.horizontal }
            col[#col + 1] = r
        end
        r[#r + 1] = c
    end
    return col
end

local function line(text, content)
    return wibox.widget {
        {
            { markup = span(P.dim, text, ' size="small"'), forced_width = LABEL_W, widget = wibox.widget.textbox },
            valign = "top", widget = wibox.container.place,
        },
        content,
        layout = wibox.layout.fixed.horizontal,
    }
end

local function heading(text)
    return { markup = span(P.dim, text), widget = wibox.widget.textbox }
end

-- unique resolutions, largest first; refresh rates of one resolution
local function resolutions(o)
    local seen, out = {}, {}
    for _, m in ipairs(get(o, "modes") or {}) do
        local k = m.width .. "x" .. m.height
        if not seen[k] then
            seen[k] = { width = m.width, height = m.height, refresh = m.refresh, preferred = m.preferred }
            out[#out + 1] = seen[k]
        elseif m.refresh > seen[k].refresh then
            seen[k].refresh = m.refresh
        end
        if m.preferred then seen[k].preferred = true end
    end
    table.sort(out, function(a, b)
        if a.width * a.height ~= b.width * b.height then return a.width * a.height > b.width * b.height end
        return a.width > b.width
    end)
    return out
end

local function refreshes(o, w, h)
    local seen, out = {}, {}
    for _, m in ipairs(get(o, "modes") or {}) do
        if m.width == w and m.height == h then
            local k = hz(m.refresh)
            if not seen[k] then seen[k] = true; out[#out + 1] = m.refresh end
        end
    end
    table.sort(out, function(a, b) return a > b end)
    return out
end

local TRANSFORMS = { { 0, "Normal" }, { 1, "90°" }, { 2, "180°" }, { 3, "270°" } }

local function output_card(o, n_enabled)
    local m = cur_mode(o)
    local on = o.enabled
    local sub
    if on and m then
        sub = string.format("%d×%d · %s Hz · %d%%", m.width, m.height, hz(m.refresh),
                            math.floor((get(o, "scale") or 1) * 100 + 0.5))
    else
        sub = "Off"
    end
    local toggle   -- the last display that's on can't be turned off
    if not on then
        toggle = chip("Turn on", false, function() M.set_output_enabled(o, true) end)
    elseif n_enabled > 1 then
        toggle = chip("Turn off", false, function() M.set_output_enabled(o, false) end)
    end
    toggle = toggle and { toggle, valign = "center", widget = wibox.container.place }
    local header = wibox.widget {
        {
            {
                { image = icon(is_builtin(o) and "laptop" or "display", on and P.fg or P.dim), resize = true,
                  forced_width = dpi(18), forced_height = dpi(18), widget = wibox.widget.imagebox },
                valign = "center", widget = wibox.container.place,
            },
            {
                { markup = span(on and P.fg or P.dim, esc(label(o))), ellipsize = "end", widget = wibox.widget.textbox },
                { markup = span(P.dim, esc(o.name .. " · " .. sub), ' size="small"'), ellipsize = "end",
                  widget = wibox.widget.textbox },
                layout = wibox.layout.fixed.vertical,
            },
            spacing = dpi(10),
            layout  = wibox.layout.fixed.horizontal,
        },
        nil,
        toggle,
        layout = wibox.layout.align.horizontal,
    }
    local col = { header, spacing = dpi(6), layout = wibox.layout.fixed.vertical }
    if on and m then
        -- resolution: current one as a chip; click shows the full list
        local res = {}
        if expanded[o.name] then
            for _, r in ipairs(resolutions(o)) do
                local cur = r.width == m.width and r.height == m.height
                res[#res + 1] = chip(string.format("%d×%d%s", r.width, r.height, r.preferred and " ★" or ""), cur,
                    function()
                        expanded[o.name] = nil
                        -- keep the refresh rate if the new resolution has it, else its best
                        local want
                        for _, rr in ipairs(refreshes(o, r.width, r.height)) do
                            if hz(rr) == hz(m.refresh) then want = rr end
                        end
                        M.set_mode(o, { width = r.width, height = r.height, refresh = want or r.refresh })
                    end)
            end
            res[#res + 1] = chip("▴", false, function() expanded[o.name] = nil; render_popup() end)
            col[#col + 1] = line("Resolution", chip_rows(res, 3))
        else
            col[#col + 1] = line("Resolution", {
                chip(string.format("%d×%d ▾", m.width, m.height), false,
                     function() expanded[o.name] = true; render_popup() end, "★ = the display's preferred mode"),
                layout = wibox.layout.fixed.horizontal,
            })
        end
        local rates = {}
        for _, r in ipairs(refreshes(o, m.width, m.height)) do
            rates[#rates + 1] = chip(hz(r) .. " Hz", hz(r) == hz(m.refresh),
                function() M.set_mode(o, { width = m.width, height = m.height, refresh = r }) end)
        end
        if #rates > 1 then col[#col + 1] = line("Refresh", chip_rows(rates, 4)) end
        local sc = {}
        local cur_s = get(o, "scale") or 1
        for _, s in ipairs(cfg.scales) do
            sc[#sc + 1] = chip(string.format("%d%%", math.floor(s * 100 + 0.5)), math.abs(s - cur_s) < 0.001,
                function() M.set_scale(o, s) end)
        end
        col[#col + 1] = line("Scale", chip_rows(sc, 6))
        local tr = {}
        local cur_t = get(o, "transform") or 0
        for _, t in ipairs(TRANSFORMS) do
            tr[#tr + 1] = chip(t[2], cur_t == t[1], function() M.set_transform(o, t[1]) end)
        end
        col[#col + 1] = line("Rotation", chip_rows(tr, 4))
    end
    return wibox.widget {
        { col, margins = dpi(10), widget = wibox.container.margin },
        bg = P.bg1 .. "66", shape = ui.rounded(dpi(8)), forced_width = ROW_W,
        widget = wibox.container.background,
    }
end

local PRESETS = {
    { "join",     "Join" },
    { "mirror",   "Mirror" },
    { "external", "External only" },
    { "builtin",  "Built-in only" },
}
local SIDES = { { "left", "← Left" }, { "right", "Right →" }, { "above", "↑ Above" }, { "below", "↓ Below" } }

local function available_presets()
    local b, ext = split()
    local t = {}
    for _, p in ipairs(PRESETS) do
        local ok = #ext > 0 and (p[1] ~= "mirror" or (b and have_mirror()))
            and ((p[1] ~= "external" and p[1] ~= "builtin") or b)
        if ok then t[#t + 1] = p end
    end
    return t
end

render_popup = function()
    local preset, side = detect()
    local rows = { spacing = dpi(8), layout = wibox.layout.fixed.vertical }
    rows[#rows + 1] = heading("Displays")
    local pc = {}
    for _, p in ipairs(available_presets()) do
        pc[#pc + 1] = chip(p[2], p[1] == preset, function() M.set_preset(p[1], side) end)
    end
    if not have_mirror() then
        pc[#pc + 1] = chip("Mirror", false, nil, "Install wl-mirror to mirror displays")
    end
    rows[#rows + 1] = line("Mode", chip_rows(pc, 3))
    if preset == "join" then
        local sc = {}
        for _, s in ipairs(SIDES) do
            sc[#sc + 1] = chip(s[2], s[1] == side, function() M.set_preset("join", s[1]) end)
        end
        rows[#rows + 1] = line("External is", chip_rows(sc, 4))
    end
    local n_enabled = 0
    for _, o in ipairs(list()) do if o.enabled then n_enabled = n_enabled + 1 end end
    for _, o in ipairs(list()) do rows[#rows + 1] = output_card(o, n_enabled) end
    popup.widget = wibox.widget { rows, margins = dpi(10), widget = wibox.container.margin }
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
    if #list() < 2 then return end
    expanded = {}
    render_popup()
    local s = awful.screen.focused()
    local wa, mc = s.workarea, mouse.coords()
    local width = ROW_W + 2 * dpi(10) + 2 * dpi(2)
    popup.screen = s
    popup.x = math.max(wa.x + dpi(6), math.min(mc.x - math.floor(width / 2), wa.x + wa.width - width - dpi(6)))
    popup.y = wa.y + dpi(6)
    for t in pairs(_G.somewm_tooltips or {}) do
        if t.visible then t.visible = false end
    end
    popup.visible = true
end

-- ---------------------------------------------- Super+P style switcher
local sw = {}
local function sw_render()
    local tiles = { spacing = dpi(8), layout = wibox.layout.fixed.horizontal }
    for i, p in ipairs(sw.items) do
        local sel = i == sw.idx
        tiles[#tiles + 1] = wibox.widget {
            {
                {
                    { image = icon(p[1] == "builtin" and "laptop" or "display", P.fg),
                      resize = true, forced_width = dpi(40), forced_height = dpi(40),
                      widget = wibox.widget.imagebox },
                    halign = "center", widget = wibox.container.place,
                },
                { markup = span(P.fg, p[2]), halign = "center", widget = wibox.widget.textbox },
                spacing = dpi(8), layout = wibox.layout.fixed.vertical,
            },
            forced_width = dpi(120),
            margins = dpi(14), widget = wibox.container.margin,
        }
        tiles[#tiles] = wibox.widget { tiles[#tiles], bg = sel and P.bg1 or nil,
                                       border_width = dpi(2), border_color = sel and P.border or "#00000000",
                                       shape = ui.rounded(dpi(8)), widget = wibox.container.background }
    end
    sw.popup.widget = wibox.widget { tiles, margins = dpi(12), widget = wibox.container.margin }
end

function M.cycle()
    local items = available_presets()
    if #items == 0 then return end
    if not sw.popup then
        sw.popup = awful.popup {
            widget = wibox.widget.textbox(), ontop = true, visible = false,
            bg = beautiful.bg_normal, border_width = dpi(2), border_color = P.accent,
            shape = ui.rounded(dpi(12)),
        }
        ui.on_accent(function(col) if sw.popup then sw.popup.border_color = col end end)
        pcall(function() require("escclose").register(sw.popup, function()
            sw.timer:stop(); sw.popup.visible = false
        end) end)
        sw.timer = gears.timer { timeout = 1.0, single_shot = true, callback = function()
            sw.popup.visible = false
            local p = sw.items[sw.idx]
            if p and p[1] ~= detect() then M.set_preset(p[1]) end
        end }
    end
    if not sw.popup.visible then
        sw.items = items
        local cur = detect()
        sw.idx = 1
        for i, p in ipairs(items) do if p[1] == cur then sw.idx = i end end
    end
    sw.idx = sw.idx % #sw.items + 1
    sw_render()
    sw.popup.screen = awful.screen.focused()
    awful.placement.centered(sw.popup, { parent = awful.screen.focused() })
    sw.popup.visible = true
    sw.timer:again()
end

-- ------------------------------------------------------------- bar icon
function M.widget(wrap)
    local img = wibox.widget { image = icon("display", P.fg), resize = true,
        forced_width = dpi(16), forced_height = dpi(16), widget = wibox.widget.imagebox }
    local w = wibox.widget { img, left = dpi(3), right = dpi(3), top = dpi(5), bottom = dpi(5),
        widget = wibox.container.margin }
    w:buttons(gears.table.join(
        awful.button({}, 1, M.dropdown),
        awful.button({}, 3, M.cycle)))
    awful.tooltip {
        objects = { w },
        timer_function = function()
            local preset, side = detect()
            local t = {}
            for _, p in ipairs(PRESETS) do
                if p[1] == preset then
                    t[1] = p[2] .. (preset == "join" and (" (external " .. side .. ")") or "")
                end
            end
            for _, o in ipairs(list()) do
                local m = cur_mode(o)
                t[#t + 1] = label(o) .. " — " .. ((o.enabled and m)
                    and string.format("%d×%d @ %s Hz", m.width, m.height, hz(m.refresh)) or "off")
            end
            return table.concat(t, "\n")
        end,
    }
    local outer = wrap and wrap(w) or w
    outer.visible = #list() > 1
    outers[outer] = true
    return outer
end

function M.setup(args) for k, v in pairs(args or {}) do cfg[k] = v end end

-- -------------------------------------------------------------- hotplug
local last_set
local function on_outputs_changed()
    local b, ext = split()
    local any_on = false
    for _, o in ipairs(list()) do if o.enabled then any_on = true end end
    if not any_on and b then b.enabled = true end      -- never leave everything dark
    if mirror_running() then
        local ext_on = false
        for _, o in ipairs(ext) do if o.enabled then ext_on = true end end
        if not ext_on then stop_mirror() end
    end
    local key = setkey()
    if key ~= last_set then
        last_set = key
        if confirm.snap then confirm_close() end      -- the set changed under the question
        for _, o in ipairs(list()) do restore_output(o) end
        local saved = store.sets[key]
        if saved and #ext > 0 then
            apply_preset(saved.preset, saved.side)
        elseif #ext > 0 then
            local _, side = detect()
            relayout(side)
        end
    end
    update()
end
local hotplug = gears.timer { timeout = 0.6, single_shot = true, callback = on_outputs_changed }

load_store()
output.connect_signal("added", function() last_set = nil; hotplug:again() end)   -- re-plug → re-apply
output.connect_signal("removed", function() hotplug:again() end)
for _, sig in ipairs({ "property::enabled", "property::mode", "property::scale",
                       "property::transform", "property::position" }) do
    output.connect_signal(sig, update)
end
client.connect_signal("request::unmanage", function(c) if is_mirror_client(c) then update() end end)

M._detect, M._list, M._store, M._relayout = detect, list, function() return store end, relayout   -- test hooks
M._changed, M._commit = on_outputs_changed, commit

return M
