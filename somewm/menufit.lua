-- Screen-edge aware awful.menu submenus.
--
-- somewm's awful.menu opens every submenu to the right of its item, top
-- aligned, with no flipping. require("menufit") (before any menu is built)
-- makes each submenu open on the left when the right side has no room, and
-- grow upwards (bottom aligned with its item) when it would run off the bottom.
-- A root menu shown without explicit coords opens under the cursor, nudged
-- left/up only as far as needed to stay on screen (ui.menu_coords).
local amenu      = require("awful.menu")
local attachment = require("awful._attachment")

local by_item  = setmetatable({}, { __mode = "k" })   -- item._background -> { menu, index }
local by_wibox = setmetatable({}, { __mode = "k" })   -- menu.wibox -> menu

local function track(m)
    by_wibox[m.wibox] = m
    for i, it in ipairs(m.items) do
        if it._background then by_item[it._background] = { menu = m, index = i } end
    end
end

local orig_new = amenu.new
amenu.new = function(...)
    local m = orig_new(...)
    track(m)
    -- the compositor reports a menu's geometry a frame late, so remember where
    -- the root was asked to open (children record theirs in next_to below)
    local orig_show = m.show
    m.show = function(self, args)
        if not self.parent then
            args = args or {}
            args.coords = args.coords or require("ui").menu_coords(self.items, self.theme)
            self._fit_pos = { x = args.coords.x, y = args.coords.y }
        end
        return orig_show(self, args)
    end
    -- items added later (menu:add) need mapping too
    local orig_add = m.add
    m.add = function(self, ...)
        local r = orig_add(self, ...)
        track(self)
        return r
    end
    return m
end

local orig_next_to = attachment.next_to
attachment.next_to = function(w, target, positions, anchors, ...)
    local info, child = target and by_item[target], by_wibox[w]
    if info and child and type(positions) == "table" and positions[1] == "right" then
        local parent = info.menu
        local t = child.theme
        local B = 2 * (t.border_width or 0)
        local cw = t.width + B
        local ch = #child.items * t.height + B
        local pos = parent._fit_pos or parent
        local px, py = pos.x or 0, pos.y or 0
        local pw = parent.width or (parent.theme.width + B)
        local wa = (parent.wibox.screen or mouse.screen).workarea
        local item_top = py + (info.index - 1) * parent.theme.height
        -- keep cascading the way the parent went; switch only when out of room
        local fits_r = px + pw + cw <= wa.x + wa.width
        local fits_l = px - cw >= wa.x
        local side = parent._fit_side or "right"
        if side == "right" and not fits_r and fits_l then side = "left"
        elseif side == "left" and not fits_l then side = "right" end
        child._fit_side = side
        local anchor = "front"
        if item_top + ch > wa.y + wa.height then anchor = "back" end
        child._fit_pos = {
            x = side == "right" and px + pw or px - cw,
            y = anchor == "front" and item_top or item_top + parent.theme.height - ch,
        }
        return orig_next_to(w, target, { side }, { anchor }, ...)
    end
    return orig_next_to(w, target, positions, anchors, ...)
end

return {}
