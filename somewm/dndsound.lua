-- Do Not Disturb also silences chat apps (Slack / Telegram / Viber), including
-- their incoming-call ringtones: while naughty.suspended is on, every playback
-- stream of those apps is muted, and new ones are muted as they appear
-- (event-driven via `pactl subscribe`).
--
-- WirePlumber's restore-stream remembers mute per application.name, so once an
-- app has been muted its later streams start muted (no first-ms blip). The flip
-- side: that memory outlives DND, so apps muted here are kept in a state file
-- and their next stream is unmuted after DND ends, even if they had no stream
-- open at the moment DND was switched off.
--
-- Answered calls stay audible: when a muted app opens a recording stream
-- (microphone = you picked up / joined a huddle), its playback is unmuted, and
-- muted again when the recording stops while DND is still on.
--   require("dndsound").setup()
local awful   = require("awful")
local gears   = require("gears")
local naughty = require("naughty")

local M = {}

-- matched (case-insensitive, substring) against application.name,
-- application.process.binary and application.id / flatpak id
local APPS = { "slack", "telegram", "viber" }

-- apps this module muted; survives hot reload (awesome.restart resets Lua)
local STATE = (os.getenv("XDG_CACHE_HOME") or os.getenv("HOME") .. "/.cache") .. "/somewm/dndsound-muted"

local function load_state()
    local set = {}
    local f = io.open(STATE, "r")
    if f then
        for l in f:lines() do if l ~= "" then set[l] = true end end
        f:close()
    end
    return set
end
local muted_by_us = load_state()
local function save_state()
    local f = io.open(STATE, "w")
    if not f then return end
    for k in pairs(muted_by_us) do f:write(k, "\n") end
    f:close()
end

-- one line per stream: "P\t<index>\t<mute>\t<app key>\t<match text>" for
-- playback, "R\t\t\t<app key>\t<match text>" for recording (not monitors/meters)
local QUERY = [[
{ pactl -f json list sink-inputs; pactl -f json list source-outputs; } 2>/dev/null | jq -rs '
  def key: .properties | (."application.name" // ."application.process.binary" // "");
  def txt: .properties | [."application.name", ."application.process.binary",
           ."application.id", ."pipewire.access.portal.app_id"] | map(select(.)) | join(" ") | ascii_downcase;
  (.[0][] | ["P", (.index|tostring), (.mute|tostring), key, txt]),
  (.[1][] | select((.properties."stream.monitor" // "") != "true"
                   and (.properties."media.class" // "") != "Stream/Input/Audio/Monitor"
                   and (.corked | not))
          | ["R", "", "", key, txt])
  | @tsv']]

local function is_chat(txt)
    for _, a in ipairs(APPS) do
        if txt:find(a, 1, true) then return true end
    end
    return false
end

local function set_mute(idx, on)
    awful.spawn({ "pactl", "set-sink-input-mute", idx, on and "1" or "0" }, false)
end

local busy, again = false, false
function M.sync()
    if busy then again = true; return end
    busy = true
    awful.spawn.easy_async({ "sh", "-c", QUERY }, function(out)
        local play, rec = {}, {}
        for line in out:gmatch("[^\n]+") do
            local kind, idx, mute, key, txt = line:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
            if kind and key ~= "" and is_chat(txt) then
                if kind == "P" then
                    play[#play + 1] = { idx = idx, muted = mute == "true", key = key }
                else
                    rec[key] = true
                end
            end
        end
        local dnd, changed = naughty.suspended, false
        for _, s in ipairs(play) do
            -- in a call (mic open) -> audible even during DND
            local want = dnd and not rec[s.key]
            if want then
                if not muted_by_us[s.key] then muted_by_us[s.key] = true; changed = true end
                if not s.muted then set_mute(s.idx, true) end
            elseif muted_by_us[s.key] then
                if s.muted then set_mute(s.idx, false) end
                -- DND over: forget the app; in a call: keep it to re-mute after
                if not dnd then muted_by_us[s.key] = nil; changed = true end
            end
        end
        if changed then save_state() end
        busy = false
        if again then again = false; M.sync() end
    end)
end

function M.setup()
    if M._setup then return end
    M._setup = true
    local pending = gears.timer { timeout = 0.05, single_shot = true, callback = M.sync }
    -- naughty.suspended = x goes through naughty.set_suspended, which (unlike
    -- plain properties) never emits the module-level property::suspended
    -- signal: wrap it so it does (barwidgets' bell listens to it too)
    local orig = rawget(naughty, "set_suspended")
    if orig and not rawget(naughty, "_dndsound_wrapped") then
        rawset(naughty, "_dndsound_wrapped", true)
        rawset(naughty, "set_suspended", function(value)
            local before = naughty.suspended
            orig(value)
            if naughty.suspended ~= before then
                naughty.emit_signal("property::suspended", naughty.suspended)
            end
        end)
    end
    naughty.connect_signal("property::suspended", function() pending:again() end)

    local pid, dying
    local function subscribe()
        if dying then return end
        pid = awful.spawn.with_line_callback({ "pactl", "subscribe" }, {
            stdout = function(line)
                -- new/changed playback streams, and recording start/stop (calls)
                if line:find("'new' on sink%-input") or line:find("on source%-output") then
                    pending:again()
                end
            end,
            exit = function()
                pid = nil
                if dying then return end
                gears.timer.start_new(3, function() subscribe(); M.sync(); return false end)
            end,
        })
        if type(pid) ~= "number" then pid = nil end
    end
    subscribe()
    awesome.connect_signal("exit", function()
        dying = true
        if pid then awesome.kill(pid, 15) end
    end)
    M.sync()
end

return M
