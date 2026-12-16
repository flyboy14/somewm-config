-- authprompt.lua: password prompts (polkit "Authenticate", keyring / GPG / SSH
-- pinentry) always open centred, focused and above everything, on whatever
-- workspace you are. They belong to no app window, so the focus guard in
-- workspaces.lua refused them focus, and an ontop window (1Password asking for
-- system unlock) could cover the prompt it had just opened.
local awful = require("awful")
local gears = require("gears")
local ruled = require("ruled")

local M = {}

M.classes = {
    "^polkit%-.*agent",          -- polkit-gnome-authentication-agent-1
    "^[Gg]cr%-prompter$",        -- keyring / GPG / SSH passphrases (gcr)
    "^gcr4%-ssh%-askpass$",
    "^[Pp]inentry",
}

local open = setmetatable({}, { __mode = "k" })   -- prompts on screen

local function bring(c)
    if not c.valid then return end
    c.minimized = false
    awful.placement.centered(c, { honor_workarea = true })
    c:activate { context = "auth_prompt", raise = true }   -- not a context the guard refuses
end

function M.setup()
    ruled.client.connect_signal("request::rules", function()
        ruled.client.append_rule {
            id         = "auth-prompt",
            rule_any   = { class = M.classes },
            properties = { floating = true, ontop = true, sticky = true },
            callback   = function(c)
                open[c] = true
                -- after the other rules and the first layout pass
                gears.timer.delayed_call(bring, c)
            end,
        }
    end)

    -- Another ontop window raised later (a click on 1Password) stays below.
    local function keep_above(c)
        if open[c] then return end
        for p in pairs(open) do
            if p.valid then
                gears.timer.delayed_call(function() if p.valid then p:raise() end end)
            end
        end
    end
    client.connect_signal("raised", keep_above)
    client.connect_signal("property::ontop", keep_above)
    client.connect_signal("request::unmanage", function(c) open[c] = nil end)
end

return M
