-- Hide the mouse cursor after M.timeout seconds without pointer motion; any
-- motion brings it back. Hiding = switching to a transparent xcursor theme
-- (~/.local/share/icons/somewm-invisible), which covers compositor-drawn and
-- cursor-shape-protocol cursors.
local gears = require("gears")

local M = { timeout = 10, invisible = "somewm-invisible" }

local hidden = false
local visible_theme

local function show()
    if not hidden then return end
    hidden = false
    root.cursor_theme(visible_theme)
end

local function hide()
    if hidden then return end
    hidden = true
    root.cursor_theme(M.invisible)
end

function M.setup()
    visible_theme = root.cursor_theme()
    if not visible_theme or visible_theme == M.invisible then visible_theme = "default" end
    root.cursor_theme(visible_theme)            -- in case a reload happened while hidden

    local timer = gears.timer { timeout = M.timeout, single_shot = true, callback = hide }
    timer:start()
    awesome.connect_signal("_accessibility::motion", function()
        show()
        timer:again()
    end)
    awesome.connect_signal("exit", function() if hidden then root.cursor_theme(visible_theme) end end)
    M.show, M.hide, M._timer = show, hide, timer
end

return M
