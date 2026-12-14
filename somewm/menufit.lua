-- Screen-edge aware awful.menu submenus.
--
-- somewm's awful.menu opens every submenu to the right of its item, top
-- aligned, with no flipping. require("menufit") (before any menu is built)
-- makes each submenu open on the left when the right side has no room, and
-- grow upwards (bottom aligned with its item) when it would run off the bottom.
-- The root menu still opens under the cursor; see ui.menu_coords for keeping
-- the root menu itself on screen.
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
        local px, py = parent.x or 0, parent.y or 0
        local pw = parent.width or (parent.theme.width + B)
        local wa = (parent.wibox.screen or mouse.screen).workarea
        local item_top = py + (info.index - 1) * parent.theme.height
        local side = "right"
        if px + pw + cw > wa.x + wa.width and px - cw >= wa.x then side = "left" end
        local anchor = "front"
        if item_top + ch > wa.y + wa.height then anchor = "back" end
        return orig_next_to(w, target, { side }, { anchor }, ...)
    end
    return orig_next_to(w, target, positions, anchors, ...)
end

return {}
