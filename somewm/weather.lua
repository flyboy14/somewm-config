-- weather.lua: current weather + next hours from Open-Meteo (no API key).
--
-- Location: weather.setup { lat = .., lon = .., name = ".." } pins it;
-- otherwise it is geolocated from the public IP (ipinfo.io), re-checked every
-- 6h and cached in ~/.cache/somewm/weather-loc so restarts don't refetch.
--
--   local weather = require("weather")
--   weather.on_update(fn)        -- called after each refresh
--   weather.card(on_click)       -- widget for the clock panel

local awful     = require("awful")
local gears     = require("gears")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = {}

local P = require("ui").C   -- theme palette (ui.lua)
local C = {
    label = P.dim,
    value = P.fg,
}

local cfg = { refresh = 1800, loc_refresh = 6 * 3600, hours = 5, step = 2 }
local state = { loc = nil, loc_time = 0, cur = nil, hourly = {}, updated = nil, err = nil }
local listeners = {}                                   -- module-level, kept
local owned = setmetatable({}, { __mode = "k" })        -- fn -> true, kept alive by its owner widget
local esc = gears.string.xml_escape

local CACHE = gears.filesystem.get_cache_dir() .. "weather-loc"

local DESC = {
    [0] = "Clear sky", [1] = "Mainly clear", [2] = "Partly cloudy", [3] = "Overcast",
    [45] = "Fog", [48] = "Rime fog",
    [51] = "Light drizzle", [53] = "Drizzle", [55] = "Dense drizzle",
    [56] = "Freezing drizzle", [57] = "Freezing drizzle",
    [61] = "Light rain", [63] = "Rain", [65] = "Heavy rain",
    [66] = "Freezing rain", [67] = "Freezing rain",
    [71] = "Light snow", [73] = "Snow", [75] = "Heavy snow", [77] = "Snow grains",
    [80] = "Rain showers", [81] = "Rain showers", [82] = "Violent showers",
    [85] = "Snow showers", [86] = "Snow showers",
    [95] = "Thunderstorm", [96] = "Thunderstorm, hail", [97] = "Heavy thunderstorm",
    [99] = "Thunderstorm, hail",
}

local function icon(code, is_day)
    code = tonumber(code) or -1
    local night = tonumber(is_day) == 0
    if code == 0 then return night and "🌙" or "☀️" end
    if code == 1 then return night and "🌙" or "🌤️" end
    if code == 2 then return night and "☁️" or "⛅" end
    if code == 3 then return "☁️" end
    if code == 45 or code == 48 then return "🌫️" end
    if code >= 51 and code <= 57 then return "🌦️" end
    if (code >= 61 and code <= 67) or (code >= 80 and code <= 82) then return "🌧️" end
    if (code >= 71 and code <= 77) or code == 85 or code == 86 then return "🌨️" end
    if code >= 95 then return "⛈️" end
    return "🌡️"
end

local function notify()
    for _, fn in ipairs(listeners) do pcall(fn) end
    for fn in pairs(owned) do pcall(fn) end
end

-- on_update(fn[, owner]): with an owner (a widget), fn lives only as long as
-- the owner does (widgets of unplugged screens get collected).
function M.on_update(fn, owner)
    if owner then
        owner._weather_listeners = owner._weather_listeners or {}
        table.insert(owner._weather_listeners, fn)
        owned[fn] = true
    else
        table.insert(listeners, fn)
    end
end

local function fetch_weather()
    local loc = state.loc
    if not loc then return end
    local url = string.format(
        "https://api.open-meteo.com/v1/forecast?latitude=%s&longitude=%s"
        .. "&current=temperature_2m,apparent_temperature,weather_code,is_day"
        .. "&hourly=temperature_2m,weather_code,is_day&forecast_hours=%d"
        .. "&timeformat=unixtime&timezone=auto",
        loc.lat, loc.lon, cfg.hours * cfg.step + 1)
    -- Flatten JSON with jq into "C ..." and "H ..." lines (no Lua JSON lib).
    local jq = [[
"C \(.current.temperature_2m) \(.current.apparent_temperature) \(.current.weather_code) \(.current.is_day)",
(.hourly as $h | range(0; $h.time|length) |
  "H \($h.time[.]) \($h.temperature_2m[.]) \($h.weather_code[.]) \($h.is_day[.])")]]
    awful.spawn.easy_async({ "sh", "-c",
        'curl -fsS --max-time 10 "$1" | jq -r "$2"', "sh", url, jq },
        function(out, _, _, code)
            if code ~= 0 or not out:match("^C ") then
                state.err = "weather unavailable"
                notify()
                return
            end
            local hourly = {}
            for line in out:gmatch("[^\n]+") do
                local t, a, b, c, d = line:match("^(%u) (%S+) (%S+) (%S+) (%S+)")
                if t == "C" then
                    state.cur = { temp = tonumber(a), feels = tonumber(b), code = tonumber(c), is_day = tonumber(d) }
                elseif t == "H" then
                    hourly[#hourly + 1] = { time = tonumber(a), temp = tonumber(b), code = tonumber(c), is_day = tonumber(d) }
                end
            end
            state.hourly, state.updated, state.err = hourly, os.time(), nil
            notify()
        end)
end

local function save_loc()
    local f = io.open(CACHE, "w")
    if f then
        f:write(string.format("%s\n%s\n%s\n%d\n", state.loc.lat, state.loc.lon, state.loc.name, state.loc_time))
        f:close()
    end
end

local function load_loc()
    local f = io.open(CACHE, "r")
    if not f then return end
    local lat, lon, name, t = f:read("*l", "*l", "*l", "*l")
    f:close()
    if lat and lon then
        state.loc = { lat = lat, lon = lon, name = name or "" }
        state.loc_time = tonumber(t) or 0
    end
end

-- Location comes from vpn.lua's public-IP lookup (one ipinfo.io request
-- shared by both); a lookup that lands in another city re-locates the weather.
local function take_loc(info)
    local lat, lon = (info and info.loc or ""):match("^(%-?[%d.]+),(%-?[%d.]+)$")
    if not lat then return false end
    state.loc = { lat = lat, lon = lon, name = info.city or "" }
    state.loc_time = os.time()
    save_loc()
    return true
end

local function geolocate(done)
    local vpn = require("vpn")
    local info = vpn.ipinfo()
    if info.ip_time and os.time() - info.ip_time < 600 and take_loc(info) then
        if done then done() end
        return
    end
    vpn.on_ip(function(i)
        take_loc(i)
        if done then done() end
        return true   -- one-shot
    end)
    vpn.refresh_ip()
end

local function refresh()
    if cfg.pinned or (state.loc and os.time() - state.loc_time < cfg.loc_refresh) then
        fetch_weather()
    else
        geolocate(fetch_weather)
    end
end
M.refresh = refresh

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if cfg.lat and cfg.lon then
        state.loc = { lat = tostring(cfg.lat), lon = tostring(cfg.lon), name = cfg.name or "" }
        cfg.pinned = true
    else
        load_loc()
    end
    if started then return end
    started = true
    gears.timer { timeout = cfg.refresh, autostart = true, call_now = true, callback = refresh }
end

---------------------------------------------------------------------------
-- Widget: emoji live in their own textboxes (colour-emoji glyphs swallow the
-- foreground colour of text that follows them in the same layout).
---------------------------------------------------------------------------
-- Fog is an SVG: Noto draws that emoji as an opaque square tile.
local FOG = "🌫️"
local function emoji(e, size)
    if e == FOG then
        local px = dpi(math.floor(size * 1.6 + 0.5))   -- about the emoji's size at this pt
        return wibox.widget {
            {
                image = gears.filesystem.get_configuration_dir() .. "icons/fog.svg",
                resize = true, forced_width = px, forced_height = px,
                widget = wibox.widget.imagebox,
            },
            halign = "center", valign = "center",
            widget = wibox.container.place,
        }
    end
    return wibox.widget {
        markup = string.format('<span font="Noto Color Emoji %d">%s</span>', size, e),
        halign = "center",
        widget = wibox.widget.textbox,
    }
end

local function text(markup, align)
    return wibox.widget { markup = markup, halign = align or "left", widget = wibox.widget.textbox }
end

local function dim(s, size)
    return string.format('<span foreground="%s"%s>%s</span>', C.label,
        size and (' size="' .. size .. '"') or "", esc(s))
end

M.icon_widget = emoji   -- (icon, pt size) -> widget

-- Current conditions for compact displays (bar): nil until the first fetch.
function M.current()
    local cur = state.cur
    if not cur then return nil end
    return {
        icon = icon(cur.code, cur.is_day), temp = math.floor(cur.temp + 0.5),
        desc = DESC[cur.code] or "", place = state.loc and state.loc.name or "",
    }
end

-- The `weather` alias (.zshrc) in a terminal tab; the shell stays open after it.
function M.open_terminal()
    pcall(function() require("workspaces").note_launch("foot") end)
    awful.spawn({ gears.filesystem.get_configuration_dir() .. "footmux", "-e", "zsh -ic 'weather; exec zsh'" })
end

-- on_click: left click on the card; right click refreshes
function M.card(on_click)
    local cur = state.cur
    if not cur then
        return text(dim(state.err or "Loading weather…"))
    end

    local now = wibox.widget {
        emoji(icon(cur.code, cur.is_day), 22),
        {
            text(string.format('<span size="x-large"><b>%d°</b></span>  %s',
                math.floor(cur.temp + 0.5), esc(DESC[cur.code] or ""))),
            text(dim(string.format("Feels %d°  ·  %s", math.floor(cur.feels + 0.5),
                state.loc and state.loc.name or ""), "small")),
            layout = wibox.layout.fixed.vertical,
        },
        spacing = dpi(10),
        layout  = wibox.layout.fixed.horizontal,
    }

    local hours = wibox.layout.flex.horizontal()
    for i = 1 + cfg.step, #state.hourly, cfg.step do
        local h = state.hourly[i]
        hours:add(wibox.widget {
            text(dim((os.date("%I %p", h.time):gsub("^0", "")), "small"), "center"),
            emoji(icon(h.code, h.is_day), 11),
            text(string.format("%d°", math.floor(h.temp + 0.5)), "center"),
            spacing = dpi(2),
            layout  = wibox.layout.fixed.vertical,
        })
    end

    local w = wibox.widget {
        now, hours,
        spacing = dpi(10),
        layout  = wibox.layout.fixed.vertical,
    }
    w:buttons {
        awful.button({}, 1, on_click or M.open_terminal),
        awful.button({}, 3, refresh),   -- re-geolocates if the cached location is stale
    }
    return w
end

return M
