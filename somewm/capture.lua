-- Screen capture: screenshots (grim + slurp + satty) and video (wf-recorder).
--   local cap = require("capture")
--   cap.area()          pick an area or window -> annotate in satty
--   cap.full()          all screens -> clipboard, no editor
--   cap.record("area" | "screen")   start; any call while recording stops it
--   cap.widget(wrap)    red dot + elapsed time, only while recording; click = stop
--
-- Picking: drag an area, or click a window (click the desktop or bar = whole
-- screen). Esc or right click cancels. The picture is taken when the key is
-- pressed, before the picker shows, so open menus and tooltips are kept.
-- Unfocused-window dimming (dim.lua) is lifted while a picture or video is taken.
local awful     = require("awful")
local gears     = require("gears")
local naughty   = require("naughty")
local wibox     = require("wibox")
local beautiful = require("beautiful")
local dpi       = beautiful.xresources.apply_dpi

local M = { recording = false }

local HOME = os.getenv("HOME")
local cfg = {
    videos = HOME .. "/Videos/Recordings",
    device = "/dev/dri/renderD128",
    fps    = 60,
    audio  = "@DEFAULT_MONITOR@",   -- what you hear; false = silent video
}
local SATTY_CONF = gears.filesystem.get_configuration_dir() .. "satty.toml"

local function stamp() return os.date("%Y-%m-%d_%H-%M-%S") end

local function notify(title, text, extra)
    local a = { title = title, message = text, timeout = 3, app_name = "screenshot" }
    for k, v in pairs(extra or {}) do a[k] = v end
    return naughty.notification(a)
end

local function dim_pause(name, on) require("dim").pause(name, on) end

------------------------------------------------------------------ picking
local function contains(a, b)
    return a.x <= b.x and a.y <= b.y and a.x + a.width >= b.x + b.width
        and a.y + a.height >= b.y + b.height
end

-- Clickable rectangles for slurp: visible windows (not those fully covered by
-- a window above them), front to back, then the whole screen ("whole" = nothing
-- in front of it is dimmed). The stock slurp takes the smallest one hit instead.
local function boxes()
    local out = {}
    local function add(g, label)
        out[#out + 1] = string.format("%d,%d %dx%d", g.x, g.y, g.width, g.height) .. (label and " " .. label or "")
    end
    for s in screen do
        local above, sg = {}, s.geometry
        for _, c in ipairs(require("dim").stack(s)) do
            if c.valid and c:isvisible() and not c.minimized and not c.hidden then
                local g = c:geometry()
                local x, y = math.max(g.x, sg.x), math.max(g.y, sg.y)
                local r = { x = x, y = y,
                            width  = math.min(g.x + g.width, sg.x + sg.width) - x,
                            height = math.min(g.y + g.height, sg.y + sg.height) - y }
                local covered = r.width < 1 or r.height < 1
                for _, a in ipairs(above) do covered = covered or contains(a, r) end
                if not covered then above[#above + 1] = r; add(r) end
            end
        end
        add(sg, "whole")
    end
    return table.concat(out, "\n")
end

-- bash: $1 = boxes; sets x y w h. Exit 3 = cancelled (or a stray click).
-- slurp with slurp-stacked.patch (-S, ~/aur/slurp-stacked) keeps windows in front
-- of the hovered one dimmed; the system slurp works too, without that.
-- Border: neutral text colour, not the accent the window borders already use.
local PICK = "edge='" .. (beautiful.fg_normal or "#ebdbb2"):sub(1, 7) .. "ff'\n" .. [[
sl="$HOME/.local/lib/somewm/slurp"; st=-S
"$sl" -h >/dev/null 2>&1 || { sl=slurp; st=; }
g=$(printf '%s\n' "$1" | "$sl" $st -d -b '#000000a6' -B '#000000a6' -s '#00000000' -c "$edge" -w 2 -f '%x %y %w %h'); rc=$?
[ $rc = 1 ] && exit 3
[ $rc = 0 ] || exit 1
read -r x y w h <<< "$g"
[ "$w" -ge 5 ] && [ "$h" -ge 5 ] || exit 3
]]

------------------------------------------------------------------ screenshots
-- $1 boxes  $2,$3 layout origin  $4 layout width
-- The picture is one image of all screens at the highest scale in use, so the
-- picked area is moved to its origin and scaled before cropping.
-- satty forgets its tool, colours and sizes on exit. A build with
-- satty-remember.patch (~/.local/lib/somewm/satty) writes them to $SATTY_STATE
-- on every change; they are appended to the config of the next start. Without
-- that build the system satty is used and just does not save new choices.
local SHOT = [[
set -o pipefail
umask 077
t=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/shot.XXXXXX") || exit 1
trap 'rm -f "$t" "$t.toml"' EXIT
grim -t ppm "$t" || exit 1
echo grabbed
]] .. PICK .. [[
echo picked
iw=$(head -c 40 "$t" | tr '\n' ' ' | cut -d' ' -f2)
crop=$(awk -v ox="$2" -v oy="$3" -v lw="$4" -v iw="$iw" -v x="$x" -v y="$y" -v w="$w" -v h="$h" \
  'BEGIN { s = iw / lw; printf "%dx%d+%d+%d", w*s+.5, h*s+.5, (x-ox)*s+.5, (y-oy)*s+.5 }')
export SATTY_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/somewm/satty.toml"
mkdir -p "${SATTY_STATE%/*}"
cat "$SATTY_CONF" > "$t.toml" || exit 1
tool=
if [ -s "$SATTY_STATE" ]; then
  { echo; cat "$SATTY_STATE"; } >> "$t.toml"
  tool=$(sed -n '1s/^# tool: \([a-z-]*\)$/--initial-tool=\1/p' "$SATTY_STATE")
fi
sat="$HOME/.local/lib/somewm/satty"
"$sat" --version >/dev/null 2>&1 || sat=satty
magick "ppm:$t" -crop "$crop" +repage -define png:compression-level=1 png:- | "$sat" --config "$t.toml" $tool -f -
]]

local picking = false

local function failed(what, err)
    notify(what .. " failed", gears.string.xml_escape((err or ""):sub(-300)), { urgency = "critical", timeout = 8 })
end

-- Lift the dimming, give the compositor time to draw a frame without it, run.
local function undimmed(fn)
    dim_pause("shot", true)
    gears.timer.start_new(0.05, function() fn(); return false end)
end

function M.area()
    if picking then return end
    picking = true
    local x0, y0, x1 = math.huge, math.huge, -math.huge
    for s in screen do
        local g = s.geometry
        x0, y0, x1 = math.min(x0, g.x), math.min(y0, g.y), math.max(x1, g.x + g.width)
    end
    local errs = {}
    local function done() picking = false; dim_pause("shot", false) end
    undimmed(function()
        local pid = awful.spawn.with_line_callback({ "env", "SATTY_CONF=" .. SATTY_CONF,
            "bash", "-c", SHOT, "capture", boxes(),
            tostring(x0), tostring(y0), tostring(x1 - x0) }, {
            stdout = function(l)
                if l == "grabbed" then dim_pause("shot", false)
                elseif l == "picked" then picking = false end   -- the editor may stay open
            end,
            stderr = function(l) errs[#errs + 1] = l end,
            exit = function(_, code)
                if code ~= 0 then done() end   -- on 0 a newer pick may be under way
                if code == 3 then return end   -- cancelled
                if code ~= 0 then return failed("Screenshot", table.concat(errs, "\n")) end
            end,
        })
        if type(pid) ~= "number" then done(); failed("Screenshot", tostring(pid)) end
    end)
end

-- wl-copy stays in the background to serve the clipboard: it must not hold our pipes.
local FULL = [[
umask 077
t=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/shot.XXXXXX") || exit 1
trap 'rm -f "$t"' EXIT
grim -l 1 "$t" && [ -s "$t" ] || exit 1
wl-copy --type image/png < "$t" >/dev/null 2>&1 || { echo "wl-copy failed" >&2; exit 1; }
]]

function M.full()
    if picking then return end
    picking = true
    undimmed(function()
        local pid = awful.spawn.easy_async({ "bash", "-c", FULL }, function(_, err, _, code)
            picking = false
            dim_pause("shot", false)
            if code ~= 0 then return failed("Screenshot", err) end
            notify("Screenshot", "All screens copied to clipboard")
        end)
        if type(pid) ~= "number" then
            picking = false
            dim_pause("shot", false)
            failed("Screenshot", tostring(pid))
        end
    end)
end

-- The editor stays above everything, other ontop windows included: whenever
-- one of those is raised, mapped or made ontop, the editor is raised again.
-- Only file dialogs may cover it (its own "Save as").
local EDITOR, DIALOG = "com.gabm.satty", "xdg-desktop-portal-gtk"
require("ruled").client.append_rule {
    id         = "capture-editor",
    rule       = { class = "^com%.gabm%.satty$" },
    properties = { floating = true, ontop = true, raise = true, placement = awful.placement.centered },
    -- small captures open a window with almost no room between the toolbars
    callback   = function(c)
        local h = math.min(dpi(480), c.screen.workarea.height)
        if c.height < h then
            c.height = h
            awful.placement.centered(c, { honor_workarea = true })
        end
    end,
}
local function keep_editor_top(c)
    if c.class == EDITOR or c.class == DIALOG or (c.transient_for and c.transient_for.class == EDITOR) then return end
    gears.timer.delayed_call(function()
        for _, e in ipairs(client.get()) do
            if e.valid and e.class == EDITOR then e.ontop = true; e:raise() end
        end
    end)
end
for _, sig in ipairs { "raised", "request::manage", "property::ontop", "property::fullscreen" } do
    client.connect_signal(sig, keep_editor_top)
end

------------------------------------------------------------------ video
local rec   -- { pid, file, started }

local function set_recording(on)
    M.recording = on
    dim_pause("recording", on)
    pcall(function() require("screensaver").hold("recording", on) end)   -- no auto-lock meanwhile
    awesome.emit_signal("capture::recording", on)
end

function M.stop()
    if rec then awesome.kill(rec.pid, 2) end   -- SIGINT: wf-recorder finishes the file
end

local function start(where)
    local file = cfg.videos .. "/" .. stamp() .. ".mp4"
    gears.filesystem.make_directories(cfg.videos)
    -- -D: without it a motionless screen gives a file with no video in it.
    -- Limited-range bt709, tagged as such: the defaults play back washed out.
    local cmd = { "wf-recorder", "-y", "-D", "-r", tostring(cfg.fps), "-c", "h264_vaapi", "-d", cfg.device,
        "-F", "scale_vaapi=format=nv12:out_range=tv:out_color_matrix=bt709"
            .. ":out_color_primaries=bt709:out_color_transfer=bt709",
        "-p", "color_range=tv", "-p", "colorspace=bt709", "-p", "color_primaries=bt709", "-p", "color_trc=bt709",
        "-f", file }
    if cfg.audio then cmd[#cmd + 1] = "--audio=" .. cfg.audio end
    for _, a in ipairs(where) do cmd[#cmd + 1] = a end
    local errs = {}
    local pid = awful.spawn.with_line_callback(cmd, {
        stderr = function(l) errs[#errs + 1] = l; if #errs > 20 then table.remove(errs, 1) end end,
        exit = function(_, code)
            rec = nil
            set_recording(false)
            if code ~= 0 then return failed("Recording", table.concat(errs, "\n")) end
            -- as a file, so it can be pasted into a chat
            awful.spawn({ "wl-copy", "-t", "text/uri-list", "file://" .. file }, false)
            local n = notify("Recording saved", file:gsub("^" .. HOME, "~") .. "\nFile copied: paste it into a chat",
                { timeout = 6, actions = { naughty.action { name = "Open" } } })
            local function go() awful.spawn({ "xdg-open", file }) end
            n.actions[1]:connect_signal("invoked", go)
            pcall(function() require("barwidgets").set_open_handler(n, go) end)
        end,
    })
    if type(pid) ~= "number" then
        return failed("Recording", "wf-recorder did not start. Is it installed?\n" .. tostring(pid))
    end
    rec = { pid = pid, file = file, started = os.time() }
    set_recording(true)
end

function M.record(mode)
    if rec then return M.stop() end
    if picking then return end
    if mode == "screen" then
        local o = awful.screen.focused().output
        return start({ "-o", o.name })
    end
    picking = true
    awful.spawn.easy_async({ "bash", "-c", PICK .. 'echo "$x $y $w $h"', "capture", boxes() },
        function(out, err, _, code)
            picking = false
            if code == 3 then return end
            local x, y, w, h = out:match("(%-?%d+) (%-?%d+) (%d+) (%d+)")
            if code ~= 0 or not x then return failed("Recording", err) end
            -- H.264 wants even sizes
            w, h = math.floor(w / 2) * 2, math.floor(h / 2) * 2
            start({ "-g", string.format("%d,%d %dx%d", x, y, w, h) })
        end)
end

-- Reload or logout: finish the file instead of leaving a recorder nobody can stop.
awesome.connect_signal("exit", function() M.stop() end)

------------------------------------------------------------------ bar
function M.widget(wrap)
    local red = require("ui").C.red
    local label = wibox.widget { valign = "center", widget = wibox.widget.textbox }
    local dot = gears.color.recolor_image(gears.surface.load_uncached(
        gears.filesystem.get_configuration_dir() .. "icons/dot.svg"), red)
    local w = wibox.widget {
        {
            { image = dot, resize = true, forced_width = dpi(9), forced_height = dpi(9), widget = wibox.widget.imagebox },
            valign = "center", halign = "center", widget = wibox.container.place,
        },
        label,
        spacing = dpi(5), layout = wibox.layout.fixed.horizontal,
    }
    local outer = wrap and wrap(w) or w
    outer:buttons { awful.button({}, 1, M.stop) }
    awful.tooltip { objects = { w }, text = "Recording the screen. Click to stop." }
    local function tick()
        local t = rec and os.time() - rec.started or 0
        label.markup = string.format('<span foreground="%s">%d:%02d</span>', red, math.floor(t / 60), t % 60)
    end
    local timer = gears.timer { timeout = 1, callback = tick }
    local function sync()
        tick()
        outer.visible = M.recording
        if M.recording then timer:again() else timer:stop() end
    end
    sync()
    awesome.connect_signal("capture::recording", sync)
    return outer
end

function M._boxes() return boxes() end   -- test hook

return M
