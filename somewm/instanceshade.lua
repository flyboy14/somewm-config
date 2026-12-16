-- instanceshade.lua: tell windows of the same app apart by their border.
-- The focused window's border is the accent colour for an app's oldest (or
-- only) window; its 2nd, 3rd, 4th… window gets a lighter / darker shade of the
-- same accent. When an older window closes, the younger ones move up.
-- Dialogs use the shade of the window they belong to.
-- The taskbar underline (rc.lua tasklist) uses the same colour: M.color(c).
local beautiful = require("beautiful")
local gears     = require("gears")

local M = {}

-- Mix with white (> 0) or black (< 0). From the 5th window on, 2..4 repeat.
M.shades = { 0.50, -0.40, 0.78 }

local cache = {}
function M.shade(color, n)
    if n <= 1 then return color end
    local amount = M.shades[(n - 2) % #M.shades + 1]
    local key = color .. amount
    if not cache[key] then
        local r, g, b = gears.color.parse_color(color)
        local to, k = amount > 0 and 1 or 0, math.abs(amount)
        local function mix(v) return math.floor((v + (to - v) * k) * 255 + 0.5) end
        cache[key] = string.format("#%02x%02x%02x", mix(r), mix(g), mix(b))
    end
    return cache[key]
end

-- Place of c among its app's windows, oldest first (ids only ever grow and
-- survive a config reload).
function M.index(c)
    for _ = 1, 8 do
        if not (c.transient_for and c.transient_for.valid) then break end
        c = c.transient_for
    end
    local class, n = (c.class or ""):lower(), 1
    if class == "" then return 1 end
    for _, o in ipairs(client.get()) do
        if o ~= c and o.valid and o.id < c.id and o.type == "normal" and not o.transient_for
            and not o.skip_taskbar and (o.class or ""):lower() == class then
            n = n + 1
        end
    end
    return n
end

-- Accent shade of c, for its border and its taskbar underline.
function M.color(c) return M.shade(beautiful.border_color_active, M.index(c)) end

function M.setup()
    -- Runs after the stock handler. _border_color, not border_color: the public
    -- property would freeze the colour (see ui.set_accent).
    client.connect_signal("request::border", function(c)
        if not (c.valid and c.active) or c.urgent or c._private._user_border_color then return end
        c._border_color = M.color(c)
    end)
    client.connect_signal("property::class", function(c)
        c:emit_signal("request::border", "class", {})
        local list = c.screen and c.screen.mytasklist
        if list then list._do_tasklist_update() end
    end)
    -- An older window closed: the focused one may have moved up.
    client.connect_signal("request::unmanage", function()
        gears.timer.delayed_call(function()
            local f = client.focus
            if f and f.valid then f:emit_signal("request::border", "unmanage", {}) end
        end)
    end)
end

return M
