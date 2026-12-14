-- Vertically centre text in the top bar. Clay centres a textbox by its full
-- font box (ascent + descent), so digits/caps sit ~1.5px below the icons.
-- For textboxes drawn in a wibox flagged with `_text_lift = <px>`, add that
-- much bottom padding: the centred box grows downward and the glyphs move up
-- by half of it. Other wiboxes (popups, taskbar) are untouched.
local textbox = require("wibox.widget.textbox")

local M = {}

function M.setup()
    if textbox._lift_wrapped then return end
    textbox._lift_wrapped = true
    local orig = textbox._clay.describe
    textbox._clay.describe = function(w, fg, st, ...)
        local node = orig(w, fg, st, ...)
        local wb = st and st.context and st.context.wibox
        local lift = wb and rawget(wb, "_text_lift")
        if lift and node and node.specs and not node.pad then
            node.pad = { 0, 0, 0, lift }
        end
        return node
    end
end

return M
