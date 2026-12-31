-- GNOME workspace setup ported to somewm tags.
--
--  * Static 9 workspaces (org.gnome.mutter dynamic-workspaces=false,
--    wm.preferences workspace-names) on every monitor
--    (mutter workspaces-only-on-primary=false).
--  * auto-move-windows: app -> workspace defaults (application-list).
--  * SmartAutoMove-style memory: when you move a window to another workspace
--    with the keys/taglist, that app's new windows open there from then on.
--    Forget with Mod4+Shift+BackSpace (focused app), or delete
--    ~/.cache/somewm/workspace-memory.
local awful = require("awful")
local gears = require("gears")
local ruled = require("ruled")

local M = {}

M.names = { "home", "web", "ed", "ide", "media", "vm", "etc", "im", "game" }

-- Keys are lowercased Wayland app_id or X11 WM_CLASS/instance.
M.static = {
    -- web
    ["google-chrome"]               = "web",
    ["org.qutebrowser.qutebrowser"] = "web",
    ["qutebrowser"]                 = "web",
    ["firefox"]                     = "web",
    -- home
    ["org.gnome.nautilus"]          = "home",
    ["worker"]                      = "home",
    -- ed
    ["code-oss"]                    = "ed",
    ["code - oss"]                  = "ed",
    -- ide
    ["dbeaver"]                     = "ide",
    ["lens"]                        = "ide",
    -- media
    ["reaper"]                      = "media",
    ["tidal-hifi"]                  = "media",
    ["twitch"]                      = "media",
    ["vlc"]                         = "media",
    ["org.videolan.vlc"]            = "media",
    ["mpv"]                         = "media",
    -- game
    ["gallean"]                     = "game",
    ["fheroes2"]                    = "game",
    -- etc
    ["rqbit-desktop"]               = "etc",
    -- vm
    ["virtualbox manager"]          = "vm",
    ["virtualbox machine"]          = "vm",
    ["virtualbox"]                  = "vm",
    -- im
    ["slack"]                       = "im",
    ["zoom"]                        = "im",
    ["discord"]                     = "im",
    ["org.telegram.desktop"]        = "im",
    ["telegramdesktop"]             = "im",
    ["viber"]                       = "im",
    ["viberpc"]                     = "im",
}

-- Pinned: always this workspace, beats learned memory (moving the window
-- by hand doesn't re-learn it). Keys = lowercased class/instance.
M.pinned = {}

local memfile = gears.filesystem.get_cache_dir() .. "workspace-memory"
M.learned = {}

local function load_memory()
    local f = io.open(memfile, "r")
    if not f then return end
    for line in f:lines() do
        local k, v = line:match("^(.-)\t(.+)$")
        if k then M.learned[k] = v end
    end
    f:close()
end

local function save_memory()
    gears.filesystem.make_parent_directories(memfile)
    local f = io.open(memfile, "w")
    if not f then return end
    for k, v in pairs(M.learned) do f:write(k, "\t", v, "\n") end
    f:close()
end

local function keys_of(c)
    local ks = {}
    if c.class and c.class ~= "" then ks[#ks + 1] = c.class:lower() end
    if c.instance and c.instance ~= "" then ks[#ks + 1] = c.instance:lower() end
    -- Java apps' first windows (DBeaver's splash) are just class "java":
    -- route them by the first word of the title ("Dbeaver" -> "dbeaver").
    if c.class == "java" and c.name then
        local w = c.name:lower():match("^%S+")
        if w then ks[#ks + 1] = w end
    end
    return ks
end

-- Only "real" app windows get moved/learned; dialogs follow their parent.
local function eligible(c)
    return c.type == "normal" and not c.transient_for
end

-- A parentless dialog (DBeaver's startup prompt, ...) has no window to
-- follow, so it goes where its app's windows go (never learned from).
local function routable(c)
    return eligible(c) or (c.type == "dialog" and not c.transient_for)
end

function M.lookup(c)
    if not routable(c) then return nil end
    for _, k in ipairs(keys_of(c)) do
        if M.pinned[k] then return M.pinned[k] end
    end
    for _, k in ipairs(keys_of(c)) do
        if M.learned[k] then return M.learned[k] end
    end
    for _, k in ipairs(keys_of(c)) do
        if M.static[k] then return M.static[k] end
    end
    return nil
end

local function remember(c, t)
    if not (c and t and eligible(c)) then return end
    local k = keys_of(c)[1]
    if not k then return end
    if M.pinned[k] then return end
    if M.static[k] == t.name then
        if M.learned[k] then M.learned[k] = nil; save_memory() end
    elseif M.learned[k] ~= t.name then
        M.learned[k] = t.name
        save_memory()
    end
end

--- Move a client to a tag and remember the choice for its app.
-- Follows the window to its new workspace unless follow == false.
function M.move(c, t, follow)
    if not (c and t) then return end
    c:move_to_tag(t)
    remember(c, t)
    if follow ~= false then
        t:view_only()
        c:activate { context = "workspace_move", raise = true }
    end
end

function M.forget(c)
    if not c then return end
    local changed = false
    for _, k in ipairs(keys_of(c)) do
        if M.learned[k] then M.learned[k] = nil; changed = true end
    end
    if changed then save_memory() end
end

--- GNOME-style non-wrapping workspace left/right.
-- Skips empty workspaces, matching the taglist (filter.noempty hides them).
function M.view_relative(delta, s)
    s = s or awful.screen.focused()
    local t = s.selected_tag
    if not t then return end
    local step = delta > 0 and 1 or -1
    local i = t.index + step
    while s.tags[i] do
        if #s.tags[i]:clients() > 0 then
            s.tags[i]:view_only()
            return
        end
        i = i + step
    end
end

function M.move_relative(c, delta)
    if not c then return end
    local t = c.first_tag
    if not t then return end
    local target = c.screen.tags[t.index + delta]
    if target then M.move(c, target, true) end
end

-- Focus guard: nobody but the user takes focus or switches workspaces.
--
-- * Launch intent: run-or-raise / launcher keys call note_launch(pats).
--   The FIRST new window matching pats (any app when pats is nil) within
--   M.launch_grace seconds claims it: that one window may get focus and
--   take you to its workspace. Nothing else rides on the grace period.
-- * New windows otherwise get focus only when they belong to what you are
--   doing: a dialog of the focused window, same process or same app.
-- * Activation requests from apps (xdg-activation "client"/"startup",
--   XWayland "xwayland") are refused: no focus, no raise, no switch; the
--   window is marked urgent (taglist highlight, Super+U jumps to it).
M.launch_grace = 15
local pending   -- { t = os.time(), pats = {..} | nil }

function M.note_launch(pats)
    if type(pats) == "string" then pats = { pats } end
    pending = { t = os.time(), pats = pats }
end

local function matches(c, pats)
    local class, inst = (c.class or ""):lower(), (c.instance or ""):lower()
    for _, p in ipairs(pats) do
        p = p:lower()
        if class:find(p, 1, true) or inst:find(p, 1, true) then return true end
    end
    return false
end

-- A launch is claimed by its first window (often a splash: DBeaver, Lens);
-- the same process's windows in the next launch_family seconds (the real
-- main window) count as launched too.
M.launch_family = 60
local claimed   -- { pid = n, t = os.time() }

local function claim(c)
    if claimed and c.pid and c.pid == claimed.pid
        and os.time() - claimed.t <= M.launch_family then
        return true
    end
    if not pending or os.time() - pending.t > M.launch_grace then return false end
    if pending.pats and not matches(c, pending.pats) then return false end
    pending = nil
    claimed = c.pid and { pid = c.pid, t = os.time() } or nil
    return true
end

--- Was this window opened by the user's own launch? (claims it once)
-- Apps whose new windows always take you to them (workspace switch + focus),
-- however they were started (e.g. a video opened from Worker). Keys =
-- lowercased class/instance. Exception to the no-focus-steal rule, by request.
M.follow = {
    ["vlc"]              = true,
    ["org.videolan.vlc"] = true,
    ["mpv"]              = true,
    ["eog"]              = true,
    ["org.gnome.eog"]    = true,
}
local function follows(c)
    for _, k in ipairs({ (c.class or ""):lower(), (c.instance or ""):lower() }) do
        if M.follow[k] then return true end
    end
    return false
end

function M.launched(c)
    if not c._ws_launched then c._ws_launched = follows(c) or claim(c) end
    return c._ws_launched
end

local function related(c)
    local f = client.focus
    if not f or f == c or not f.valid then return false end
    if c.transient_for == f then return true end
    if c.pid and f.pid and c.pid == f.pid then return true end
    local a, b = (c.class or ""):lower(), (f.class or ""):lower()
    return a ~= "" and a == b
end

local function mark_ready(c)
    if c.valid and c ~= client.focus then c.urgent = true end
end

local APP_REQUEST = { client = true, startup = true, xwayland = true }
local NEW_WINDOW  = { rules = true, xwayland_map = true, new = true }

-- Link opens (GNOME parity): clicking "Open in Jira" in Slack or a link in a
-- terminal makes the browser ask for activation. somewm can't tell a token
-- made from your click from any other ("client" context), so: a link handler
-- may come forward (switching to its workspace) only within link_grace
-- seconds of a left click in a DIFFERENT window. Anything else stays urgent.
M.link_handlers = { "firefox", "org.qutebrowser.qutebrowser", "chromium", "google-chrome" }
M.link_grace    = 5
local GLib = require("lgi").GLib
local function now() return GLib.get_monotonic_time() / 1e6 end
local last_click   -- { t = seconds, c = client }
local link_log = gears.filesystem.get_cache_dir() .. "link-activate.log"
local function log_link(s)
    local f = io.open(link_log, "a")
    if f then f:write(os.date("%F %T "), s, "\n"); f:close() end
end
local function is_link_handler(c)
    local class = (c.class or ""):lower()
    for _, p in ipairs(M.link_handlers) do
        if class == p:lower() then return true end
    end
    return false
end
local link_pending   -- seconds: a link was opened via M.open_link

--- Open a URL handler (argv) for a link click: spawned by the compositor so
-- the browser gets an activation token; its activation in the next
-- link_grace seconds may come forward. Called by ~/.local/bin/firefox-link.
function M.open_link(argv)
    link_pending = now()
    log_link("OPEN " .. table.concat(argv, " "):sub(1, 200))
    awful.spawn(argv)
    return "queued"
end

local function link_open_allowed(c)
    if not is_link_handler(c) then return false end
    if link_pending and now() - link_pending <= M.link_grace then return true end
    if not last_click then return false end
    local age = now() - last_click.t
    local from = last_click.c
    return age <= M.link_grace and from ~= c and (not from.valid or from.class ~= c.class)
end

-- Tray clicks: left/middle-clicking a tray icon (Slack, Telegram, ...) makes
-- the app ask for activation with its own token ("client" context). The first
-- such request within tray_grace seconds of the click comes forward and its
-- workspace is shown (the click just expires, so map + activate both pass).
M.tray_grace = 3
local tray_click   -- { t = seconds, id = item id/app name }
local function hook_tray()
    local si = require("wibox.widget.systray_icon")
    if si._ws_tray_hooked then return end
    si._ws_tray_hooked = true
    local orig = si.mt.__call
    si.mt.__call = function(...)
        local w = orig(...)
        w:connect_signal("button::press", function(self, _, _, button)
            if button ~= 1 and button ~= 2 then return end
            local item = self._private.item
            if not item or (button == 1 and item.item_is_menu) then return end
            tray_click = { t = now(), id = tostring(item.id or item.app_name or item.title) }
        end)
        return w
    end
end

local function tray_open_allowed()
    return tray_click and now() - tray_click.t <= M.tray_grace
end

-- Bring an allowed app request to the front. The compositor sends app requests
-- without a raise hint, so letting them through only focuses the window UNDER
-- whatever is on top (max layout). Re-activate with raise once the workspace
-- switch settled; "app_open" also gets it over maximized windows (rc.lua).
local brought   -- { t = seconds, c = client }: last window brought forward
local function bring_forward(c)
    brought = { t = now(), c = c }
    if not c:isvisible() and c.first_tag then c.first_tag:view_only() end
    c.minimized = false
    gears.timer.delayed_call(function()
        if c.valid then c:activate { context = "app_open", raise = true } end
    end)
end

function M.setup()
    load_memory()
    hook_tray()

    require("awful.permissions").add_activate_filter(function(c, context)
        if awesome.startup then return nil end
        if context == "mouse_click" then last_click = { t = now(), c = c } end
        if APP_REQUEST[context] then
            if context == "startup" and M.launched(c) then return nil end
            -- browsers send two requests per link: the second is the same open
            if brought and brought.c == c and now() - brought.t <= 1 then return nil end
            if link_open_allowed(c) then
                log_link(string.format("ALLOW %s %s pid=%s (%s)", context, tostring(c.class), tostring(c.pid),
                    link_pending and "link opened" or string.format("click in %s %.1fs ago",
                        last_click.c.valid and tostring(last_click.c.class) or "?", now() - last_click.t)))
                last_click = nil   -- one click = one link; link_pending just expires
                bring_forward(c)
                return nil
            end
            if tray_open_allowed() then
                log_link(string.format("ALLOW %s %s (tray click on %s %.1fs ago)", context,
                    tostring(c.class), tray_click.id, now() - tray_click.t))
                bring_forward(c)
                return nil
            end
            if is_link_handler(c) then
                local lc = last_click
                log_link(string.format("DENY %s %s pid=%s name=%q (last click %s)", context, tostring(c.class),
                    tostring(c.pid), (c.name or ""):sub(1, 60),
                    lc and string.format("%.1fs ago in %s pid=%s same_window=%s", now() - lc.t,
                        lc.c.valid and tostring(lc.c.class) or "?", lc.c.valid and tostring(lc.c.pid) or "?",
                        tostring(lc.c == c)) or "none"))
            end
            mark_ready(c)
            return false
        elseif NEW_WINDOW[context] then
            if M.launched(c) or related(c) then return nil end
            if tray_open_allowed() then
                log_link(string.format("ALLOW %s %s (tray click on %s)", context, tostring(c.class), tray_click.id))
                return nil
            end
            mark_ready(c)
            return false
        end
        -- user-driven contexts (clicks, keys, alt-tab, tasklist, ...) pass
    end)

    ruled.client.connect_signal("request::rules", function()
        ruled.client.append_rule {
            id         = "gnome-auto-move",
            rule       = {},
            properties = {
                tag         = function(c) return M.lookup(c) end,
                -- follow only the window your own launch opened
                switchtotag = function(c)
                    return not awesome.startup and M.lookup(c) ~= nil and M.launched(c)
                end,
            },
        }
    end)

    -- Electron/Wayland apps sometimes set app_id after mapping; re-route them
    -- if that happens within the first couple of seconds.
    client.connect_signal("request::manage", function(c)
        c._ws_born = os.time()
    end)
    client.connect_signal("property::class", function(c)
        if not c._ws_born or os.time() - c._ws_born > 2 then return end
        local name = M.lookup(c)
        local t = name and awful.tag.find_by_name(c.screen, name)
        if t and c.first_tag ~= t then
            c:move_to_tag(t)
            if M.launched(c) then
                t:view_only()
                c:activate { context = "launch_follow", raise = true }
            else
                mark_ready(c)
            end
        end
    end)

    -- Windows that open on a hidden workspace without your launch: urgent.
    client.connect_signal("request::manage", function(c)
        if awesome.startup then return end
        gears.timer.delayed_call(function()
            if c.valid and not c:isvisible() and not M.launched(c) then mark_ready(c) end
        end)
    end)

    -- Your own launch activating with its token on a hidden workspace: follow.
    client.connect_signal("request::activate", function(c, context)
        if context ~= "startup" or not c.valid or c:isvisible() then return end
        local t = c.first_tag
        if t and M.launched(c) then
            t:view_only()
            c:activate { context = "launch_follow", raise = true }
        end
    end)

    -- Switch log: every workspace change with its cause, so a surprise switch
    -- can be traced (~/.cache/somewm/workspace-switches.log, last ~200 lines).
    local logfile = gears.filesystem.get_cache_dir() .. "workspace-switches.log"
    local last_activate = ""
    do  -- keep the log short: trim to the last 200 lines on each (re)load
        local f, lines = io.open(logfile, "r"), {}
        if f then
            for l in f:lines() do lines[#lines + 1] = l end
            f:close()
            if #lines > 200 then
                f = io.open(logfile, "w")
                if f then
                    for i = #lines - 199, #lines do f:write(lines[i], "\n") end
                    f:close()
                end
            end
        end
    end
    client.connect_signal("request::activate", function(c, context)
        last_activate = string.format("%s %s(%s)", os.date("%H:%M:%S"),
            tostring(context), c.valid and tostring(c.class) or "?")
    end)
    -- also log windows becoming always-on-top (they hide others from Alt+Tab)
    client.connect_signal("property::ontop", function(c)
        if not c.ontop or awesome.startup then return end
        local f = io.open(logfile, "a")
        if not f then return end
        local tb = debug.traceback("", 2):gsub("\n%s*", " <- "):gsub("/usr/share/somewm/lua/", "")
        f:write(string.format("%s ONTOP %s last_activate=[%s]%s\n",
            os.date("%F %T"), tostring(c.class), last_activate, tb:sub(1, 600)))
        f:close()
    end)
    tag.connect_signal("property::selected", function(t)
        if not t.selected or awesome.startup then return end
        local f = io.open(logfile, "a")
        if not f then return end
        local tb = debug.traceback("", 2):gsub("\n%s*", " <- "):gsub("/usr/share/somewm/lua/", "")
        f:write(string.format("%s view=%s focus=%s last_activate=[%s]%s\n",
            os.date("%F %T"), t.name, client.focus and tostring(client.focus.class) or "-",
            last_activate, tb:sub(1, 600)))
        f:close()
    end)
end

-- Per-workspace layout overrides (everything else gets the default layout).
M.layout_for = { web = awful.layout.suit.max, ed = awful.layout.suit.max, ide = awful.layout.suit.max }

function M.create_tags(s, layout)
    local tags = awful.tag(M.names, s, layout)
    for _, t in ipairs(tags) do
        if M.layout_for[t.name] then t.layout = M.layout_for[t.name] end
    end
    return tags
end

return M
