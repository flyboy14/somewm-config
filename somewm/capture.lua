-- Screen capture: screenshots (grim + slurp + satty) and video (wf-recorder).
--   local cap = require("capture")
--   cap.area()          pick an area -> annotate in satty
--   cap.window()        click a window -> annotate in satty
--   cap.full()          screen under the mouse -> clipboard, no editor
--   cap.record("area" | "screen")   start; any call while recording stops it
--   cap.widget(wrap)    red dot + elapsed time, only while recording; click = stop
--
-- Picking: drag an area; everything else is dark. A plain click, Esc or right
-- click cancels. The picture is taken when the key is pressed, before the
-- picker shows, so open menus and tooltips are kept.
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
-- bash: sets x y w h. Exit 3 = cancelled (or a stray click).
-- Border: neutral text colour, not the accent the window borders already use.
local EDGE = "edge='" .. (beautiful.fg_normal or "#ebdbb2"):sub(1, 7) .. "ff'\n"
local PICK = EDGE .. [[
g=$(slurp -d -b '#000000a6' -s '#00000000' -c "$edge" -w 2 -f '%x %y %w %h' </dev/null); rc=$?
[ $rc = 1 ] && exit 3
[ $rc = 0 ] || exit 1
read -r x y w h <<< "$g"
[ "$w" -ge 5 ] && [ "$h" -ge 5 ] || exit 3
]]

------------------------------------------------------------------ screenshots
-- bash: $t = temp file prefix; sets sat, tool and the config $t.toml.
-- satty forgets its tool, colours and sizes on exit. A build with
-- satty-remember.patch (~/.local/lib/somewm/satty) writes them to $SATTY_STATE
-- on every change; they are appended to the config of the next start. Without
-- that build the system satty is used and just does not save new choices.
local EDIT = [[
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
]]

-- $1,$2 layout origin  $3 layout width
-- The picture is one image of all screens at the highest scale in use, so the
-- picked area is moved to its origin and scaled before cropping.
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
crop=$(awk -v ox="$1" -v oy="$2" -v lw="$3" -v iw="$iw" -v x="$x" -v y="$y" -v w="$w" -v h="$h" \
  'BEGIN { s = iw / lw; printf "%dx%d+%d+%d", w*s+.5, h*s+.5, (x-ox)*s+.5, (y-oy)*s+.5 }')
]] .. EDIT .. [[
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
            "bash", "-c", SHOT, "capture",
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

-- $1 = clickable windows for slurp, front to back, labelled with their number.
-- slurp with slurp-stacked.patch (-S, ~/aur/slurp-stacked) keeps windows in front
-- of the hovered one dark; the system slurp works too, without that.
local PICK_WINDOW = EDGE .. [[
sl="$HOME/.local/lib/somewm/slurp"; st=-S
"$sl" -h >/dev/null 2>&1 || { sl=slurp; st=; }
printf '%s\n' "$1" | "$sl" $st -r -d -b '#000000a6' -B '#000000a6' -s '#00000000' -c "$edge" -w 2 -f '%l'
rc=$?; [ $rc = 1 ] && exit 3; exit $rc
]]

-- $1 = the picture, removed afterwards
local EDIT_FILE = [[
t=$1
trap 'rm -f "$t" "$t.toml"' EXIT
umask 077
]] .. EDIT .. [[
"$sat" --config "$t.toml" $tool -f - < "$t"
]]

-- Visible windows on all screens, except those fully covered by one above them.
local function windows()
    local list, out = {}, {}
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
                for _, a in ipairs(above) do
                    covered = covered or (a.x <= r.x and a.y <= r.y
                        and a.x + a.width >= r.x + r.width and a.y + a.height >= r.y + r.height)
                end
                if not covered then
                    above[#above + 1] = r
                    list[#list + 1] = c
                    out[#out + 1] = string.format("%d,%d %dx%d %d", r.x, r.y, r.width, r.height, #list)
                end
            end
        end
    end
    return list, table.concat(out, "\n")
end

-- The window's own picture (c.content), taken on the click: complete even when
-- other windows cover it or it is partly off the screen.
function M.window()
    if picking then return end
    local list, boxes = windows()
    if #list == 0 then return end
    picking = true
    local function done() picking = false; dim_pause("shot", false) end
    undimmed(function()
        local pid = awful.spawn.easy_async({ "bash", "-c", PICK_WINDOW, "capture", boxes }, function(out, err, _, code)
            done()
            if code == 3 then return end   -- cancelled
            local c = list[tonumber(out:match("%d+")) or 0]
            if code ~= 0 or not c then return failed("Screenshot", err) end
            if not c.valid then return failed("Screenshot", "The window was closed") end
            local file = string.format("%s/shot.%s.%d", os.getenv("XDG_RUNTIME_DIR") or "/tmp", stamp(), math.random(1e6))
            local ok, e = pcall(function()
                local st = gears.surface(c.content):write_to_png(file)
                assert(st == nil or tostring(st) == "SUCCESS", tostring(st))
            end)
            if not ok then os.remove(file); return failed("Screenshot", tostring(e)) end
            awful.spawn.easy_async({ "env", "SATTY_CONF=" .. SATTY_CONF, "bash", "-c", EDIT_FILE, "capture", file },
                function(_, err2, _, code2)
                    if code2 ~= 0 then failed("Screenshot", err2) end
                end)
        end)
        if type(pid) ~= "number" then done(); failed("Screenshot", tostring(pid)) end
    end)
end

-- $1 = output name.
-- wl-copy stays in the background to serve the clipboard: it must not hold our pipes.
local FULL = [[
umask 077
t=$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/shot.XXXXXX") || exit 1
trap 'rm -f "$t"' EXIT
grim -l 1 -o "$1" "$t" && [ -s "$t" ] || exit 1
wl-copy --type image/png < "$t" >/dev/null 2>&1 || { echo "wl-copy failed" >&2; exit 1; }
]]

function M.full()
    if picking then return end
    local output = mouse.screen.output.name
    picking = true
    undimmed(function()
        local pid = awful.spawn.easy_async({ "bash", "-c", FULL, "capture", output }, function(_, err, _, code)
            picking = false
            dim_pause("shot", false)
            if code ~= 0 then return failed("Screenshot", err) end
            notify("Screenshot", "Screen copied to clipboard")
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
        if not awesome.startup then require("mousewarp").to_new(c) end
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
    awful.spawn.easy_async({ "bash", "-c", PICK .. 'echo "$x $y $w $h"', "capture" },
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


return M
