-- Tray icon styling: wider spacing + partial desaturation.
--
-- somewm draws SNI tray icons through wibox.clay (no cairo draw callback),
-- so desaturation is done by wrapping the systray_icon clay describer and
-- swapping the icon's image leaf for a desaturated copy, cached per source
-- surface. Call traystyle.setup() after beautiful.init and before the
-- systray widget is created.
local beautiful = require("beautiful")
local dpi = require("beautiful.xresources").apply_dpi
local cairo = require("lgi").cairo

local M = {
    spacing    = dpi(9),
    desaturate = 0.45,   -- 0 = original colours, 1 = fully grey
    hover_pad  = dpi(3), -- horizontal padding inside each icon's hover highlight
}

-- Paint `src` (lgi surface) into a new ARGB surface, then pull saturation
-- towards grey. HSL_SATURATION with a grey source keeps hue+luminosity and
-- takes saturation 0; masking with the icon's own alpha keeps transparent
-- pixels untouched, and the mask alpha (scaled by M.desaturate) sets how far.
local function desaturated_copy(src, w, h)
    local out = cairo.ImageSurface(cairo.Format.ARGB32, w, h)
    local cr = cairo.Context(out)
    cr:set_source_surface(src, 0, 0)
    cr:paint()
    cr:set_operator(cairo.Operator.HSL_SATURATION)
    cr:push_group_with_content(cairo.Content.ALPHA)
    cr:set_source_surface(src, 0, 0)
    cr:paint_with_alpha(M.desaturate)
    local mask = cr:pop_group()
    cr:set_source_rgb(0.5, 0.5, 0.5)
    cr:mask(mask)
    out:flush()
    return out
end

local function find_image_spec(node)
    if type(node) ~= "table" then return nil end
    for _, spec in ipairs(node.specs or {}) do
        if spec.name == "image" and spec.image and spec.image_width then
            return spec
        end
    end
end

-- Hover highlight per tray icon (same look as the other bar widgets): each
-- icon the tray adds is wrapped in ui.hover with 3px side / 2px vertical
-- padding, so with 16px icons the highlight is 22x20. The tray must sit in a
-- 20px-tall slot (margin 3 top/bottom on a 26px bar).
function M.hoverable(tray)
    -- wibox.widget.systray is a singleton and rc.lua calls this once per
    -- screen: wrapping it again would nest a second hover box around every
    -- icon (24px tray -> 30px right-hand row, text centred 2px low).
    if rawget(tray, "_traystyle_hoverable") then return tray end
    rawset(tray, "_traystyle_hoverable", true)
    local ui, wibox = require("ui"), require("wibox")
    local wrap = setmetatable({}, { __mode = "k" })   -- icon -> its wrapper
    local function wrapped(w)
        if not wrap[w] then
            wrap[w] = ui.hover(wibox.container.margin(w, M.hover_pad, M.hover_pad, 2, 2))
        end
        return wrap[w]
    end
    local orig_add, orig_remove = tray.add, tray.remove_widgets
    tray.add = function(self, ...)
        local ws = { ... }
        for i, w in ipairs(ws) do ws[i] = wrapped(w) end
        return orig_add(self, (table.unpack or unpack)(ws))
    end
    tray.remove_widgets = function(self, ...)
        local ws = { ... }
        for i, w in ipairs(ws) do ws[i] = wrap[w] or w end
        return orig_remove(self, (table.unpack or unpack)(ws))
    end
    tray:_sync_items()   -- re-add the current icons through the wrapper
    return tray
end

function M.setup(opts)
    for k, v in pairs(opts or {}) do M[k] = v end
    beautiful.systray_icon_spacing = M.spacing

    if M.desaturate <= 0 then return end
    local systray_icon = require("wibox.widget.systray_icon")
    local orig = systray_icon._clay and systray_icon._clay.describe
    if not orig or systray_icon._traystyle_wrapped then return end
    systray_icon._traystyle_wrapped = true

    systray_icon._clay.describe = function(w, ...)
        local node = orig(w, ...)
        local spec = find_image_spec(node)
        if not spec then return node end
        local p = w._private
        local c = p.traystyle
        if not (c and c.src == spec.image and c.amount == M.desaturate) then
            local ok, out = pcall(function()
                local src = cairo.Surface(spec.image, false)
                return desaturated_copy(src, spec.image_width, spec.image_height)
            end)
            if not ok then return node end
            -- keep `out` referenced so its native pointer stays valid
            c = { src = spec.image, amount = M.desaturate, surface = out }
            p.traystyle = c
        end
        spec.image = c.surface._native
        return node
    end
end

return M
