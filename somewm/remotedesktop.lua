-- Minimal org.gnome.Mutter.RemoteDesktop on the session bus, so GSConnect
-- (KDE Connect protocol) can control this laptop from the phone: remote
-- mouse/touchpad, clicks and scrolling go through a virtual mouse
-- (virtual-pointer.py), keyboard input through root.fake_input. GSConnect looks for this Mutter API on Wayland and falls
-- back to Atspi (useless here) without it.
--   require("remotedesktop").setup()
-- Implements what GSConnect uses: CreateSession, Session.Start/Stop,
-- NotifyPointerMotionRelative/Absolute, NotifyPointerButton,
-- NotifyPointerAxisDiscrete, NotifyKeyboardKeysym/Keycode, Closed.
-- Note: like Mutter's, the API is open to any client on the session bus.
local lgi     = require("lgi")
local Gio     = lgi.Gio
local GLib    = lgi.GLib
local GObject = lgi.GObject

local M = {}

-- pointer_scale multiplies the phone's touchpad motion; fractional pixels
-- are carried over so slow, small finger moves are not lost to rounding.
local cfg = { pointer_scale = 1.3 }
local acc_x, acc_y = 0, 0

local BUS   = "org.gnome.Mutter.RemoteDesktop"
local PATH  = "/org/gnome/Mutter/RemoteDesktop"
local SPATH = PATH .. "/Session/"

local XML = [[
<node>
  <interface name="org.gnome.Mutter.RemoteDesktop">
    <method name="CreateSession"><arg name="session_path" type="o" direction="out"/></method>
    <property name="SupportedDeviceTypes" type="u" access="read"/>
    <property name="Version" type="i" access="read"/>
  </interface>
  <interface name="org.gnome.Mutter.RemoteDesktop.Session">
    <method name="Start"/>
    <method name="Stop"/>
    <method name="NotifyKeyboardKeycode"><arg type="u" direction="in"/><arg type="b" direction="in"/></method>
    <method name="NotifyKeyboardKeysym"><arg type="u" direction="in"/><arg type="b" direction="in"/></method>
    <method name="NotifyPointerButton"><arg type="i" direction="in"/><arg type="b" direction="in"/></method>
    <method name="NotifyPointerAxisDiscrete"><arg type="u" direction="in"/><arg type="i" direction="in"/></method>
    <method name="NotifyPointerMotionRelative"><arg type="d" direction="in"/><arg type="d" direction="in"/></method>
    <method name="NotifyPointerMotionAbsolute"><arg type="s" direction="in"/><arg type="d" direction="in"/><arg type="d" direction="in"/></method>
    <signal name="Closed"/>
    <property name="SessionId" type="s" access="read"/>
  </interface>
</node>]]

---------------------------------------------------------------- keysyms
-- xkb keycode (evdev + 8) + Shift for the US layout; keysym == codepoint for
-- printable ASCII. Text needing other layouts is not typed.
local KC = {}
local function map(chars, shifted, first, codes)
    for i = 1, #chars do
        KC[chars:byte(i)] = { codes and codes[i] or (first + i - 1), shifted }
    end
end
map("1234567890", false, 10); map("!@#$%^&*()", true, 10)
map("qwertyuiop", false, 24); map("QWERTYUIOP", true, 24)
map("asdfghjkl", false, 38);  map("ASDFGHJKL", true, 38)
map("zxcvbnm", false, 52);    map("ZXCVBNM", true, 52)
map("-=[];'`\\,./", false, 0, { 20, 21, 34, 35, 47, 48, 49, 51, 59, 60, 61 })
map("_+{}:\"~|<>?", true, 0, { 20, 21, 34, 35, 47, 48, 49, 51, 59, 60, 61 })
KC[0x20] = { 65, false }
local SPECIAL = {
    [0xff08] = 22, [0xff09] = 23, [0xff0d] = 36, [0xff8d] = 104, [0xff1b] = 9,
    [0xffff] = 119, [0xff50] = 110, [0xff57] = 115, [0xff55] = 112, [0xff56] = 117,
    [0xff51] = 113, [0xff52] = 111, [0xff53] = 114, [0xff54] = 116, [0xff63] = 118,
    [0xffe1] = 50, [0xffe2] = 62, [0xffe3] = 37, [0xffe4] = 105, [0xffe9] = 64,
    [0xffea] = 108, [0xffeb] = 133, [0xffec] = 134, [0xff67] = 135,
    [0xff13] = 127, [0xff61] = 107, [0xff14] = 78,
    -- media keys (XF86)
    [0x1008ff11] = 122, [0x1008ff12] = 121, [0x1008ff13] = 123,
    [0x1008ff14] = 172, [0x1008ff16] = 173, [0x1008ff17] = 171, [0x1008ff15] = 174,
}
for i = 0, 9 do SPECIAL[0xffbe + i] = 67 + i end      -- F1..F10
SPECIAL[0xffc8], SPECIAL[0xffc9] = 95, 96             -- F11, F12
local SHIFT = 50
local shift_held = false   -- Shift pressed by the phone itself

local function key(code, down)
    root.fake_input(down and "key_press" or "key_release", code)
end

local function keysym(sym, down)
    local special = SPECIAL[sym]
    if special then
        if special == SHIFT or special == 62 then shift_held = down end
        key(special, down)
        return
    end
    local k = KC[sym]
    if not k then return end
    local code, shifted = k[1], k[2]
    -- add Shift around shifted characters unless the phone already holds it
    if down then
        if shifted and not shift_held then key(SHIFT, true) end
        key(code, true)
    else
        key(code, false)
        if shifted and not shift_held then key(SHIFT, false) end
    end
end

---------------------------------------------------------------- pointer
local BUTTON = { [0x110] = 1, [0x111] = 3, [0x112] = 2, [0x113] = 8, [0x114] = 9 }

-- virtual-pointer.py, started on first use. fake_input clicks lack the
-- wl_pointer.frame apps wait for and skip click-to-focus; they are only the
-- fallback when the helper cannot run.
local vp, vp_in, vp_retry = nil, nil, 0

local function vp_stop()
    if vp_in then pcall(function() vp_in:close() end) end   -- EOF: helper exits
    vp, vp_in = nil, nil
end

local function vp_send(fmt, ...)
    if not vp_in then
        if os.time() < vp_retry then return false end
        vp_retry = os.time() + 10
        local script = require("gears").filesystem.get_configuration_dir() .. "virtual-pointer.py"
        local proc, err = Gio.Subprocess.new({ "python3", script }, { "STDIN_PIPE" })
        if not proc then
            require("gears").debug.print_warning("remotedesktop: virtual pointer: " .. tostring(err))
            return false
        end
        vp, vp_in = proc, proc:get_stdin_pipe()
    end
    -- non-blocking: a stuck helper must never stall the compositor
    local ok, n = pcall(function(line) return vp_in:write_nonblocking(line) end,
        string.format(fmt, ...) .. "\n")
    if ok and n and n > 0 then return true end
    vp_stop()
    return false
end

local function axis(ax, steps)
    if steps == 0 then return end
    if vp_send("s %d %d", ax == 1 and 1 or 0, math.max(-10, math.min(10, steps))) then return end
    local b
    if ax == 1 then b = steps > 0 and 7 or 6       -- horizontal: right / left
    else b = steps > 0 and 5 or 4 end              -- vertical: down / up
    for _ = 1, math.min(math.abs(steps), 10) do
        root.fake_input("button_press", b)
        root.fake_input("button_release", b)
    end
end

---------------------------------------------------------------- sessions
local sessions = {}      -- id -> { started = bool, owner = unique name }
local next_id = 0
local conn, owner_id, reg_main, reg_sessions = nil, nil, nil, {}
local node_info = Gio.DBusNodeInfo.new_for_xml(XML)
local IF_MAIN = node_info:lookup_interface(BUS)
local IF_SESS = node_info:lookup_interface(BUS .. ".Session")

local function close_session(id)
    local s = sessions[id]
    if not s then return end
    sessions[id] = nil
    if conn then
        pcall(function()
            conn:emit_signal(nil, SPATH .. id, BUS .. ".Session", "Closed", nil)
        end)
        if reg_sessions[id] then pcall(function() conn:unregister_object(reg_sessions[id]) end) end
    end
    reg_sessions[id] = nil
end

local function gears_warn(msg) require("gears").debug.print_warning(msg) end

local function session_call(id, method, p, invocation)
    local s = sessions[id]
    if not s then
        invocation:return_error_literal(Gio.dbus_error_quark(), Gio.DBusError.UNKNOWN_OBJECT, "no session")
        return
    end
    if method == "Start" then s.started = true
    elseif method == "Stop" then
        invocation:return_value(GLib.Variant("()"))
        close_session(id)
        return
    elseif s.started then
        local ok, err = pcall(function()
            if method == "NotifyPointerMotionRelative" then
                if vp_send("m %.3f %.3f", p[1] * cfg.pointer_scale, p[2] * cfg.pointer_scale) then
                    return
                end
                acc_x = acc_x + p[1] * cfg.pointer_scale
                acc_y = acc_y + p[2] * cfg.pointer_scale
                local mx = acc_x >= 0 and math.floor(acc_x) or math.ceil(acc_x)
                local my = acc_y >= 0 and math.floor(acc_y) or math.ceil(acc_y)
                acc_x, acc_y = acc_x - mx, acc_y - my
                if mx ~= 0 or my ~= 0 then root.fake_input("motion_notify", true, mx, my) end
            elseif method == "NotifyPointerMotionAbsolute" then
                root.fake_input("motion_notify", false, math.floor(p[2]), math.floor(p[3]))
            elseif method == "NotifyPointerButton" then
                local b = BUTTON[p[1]]
                if b and not vp_send("b %d %d", p[1], p[2] and 1 or 0) then
                    root.fake_input(p[2] and "button_press" or "button_release", b)
                    -- somewm's fake button events reach the app only with the
                    -- next pointer motion; a tap has none after its release.
                    root.fake_input("motion_notify", true, 1, 0)
                    root.fake_input("motion_notify", true, -1, 0)
                end
            elseif method == "NotifyPointerAxisDiscrete" then
                axis(p[1], p[2])
            elseif method == "NotifyKeyboardKeysym" then
                keysym(p[1], p[2])
            elseif method == "NotifyKeyboardKeycode" then
                key(p[1] + 8, p[2])
            end
        end)
        if not ok then gears_warn("remotedesktop: " .. tostring(err)) end
    end
    invocation:return_value(GLib.Variant("()"))
end

local function session_get_property(_, _, path)
    return GLib.Variant("s", path:match("(%d+)$") or "")
end

local function create_session(sender, invocation)
    next_id = next_id + 1
    local id = tostring(next_id)
    sessions[id] = { started = false, owner = sender }
    local path = SPATH .. id
    reg_sessions[id] = conn:register_object(path, IF_SESS,
        GObject.Closure(function(_, _, _, _, method, params, inv)
            session_call(id, method, params and params.value or {}, inv)
        end),
        GObject.Closure(function(_, _, obj_path) return session_get_property(nil, nil, obj_path) end))
    invocation:return_value(GLib.Variant("(o)", { path }))
end

-- a client that drops off the bus closes its sessions
local function watch_owners()
    conn:signal_subscribe("org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged",
        "/org/freedesktop/DBus", nil, Gio.DBusSignalFlags.NONE,
        function(_, _, _, _, _, params)   -- plain function: lgi wraps the callback itself
            local name, new = params[1], params[3]
            if new ~= "" then return end
            for id, s in pairs(sessions) do if s.owner == name then close_session(id) end end
        end)
end

local function on_bus_acquired(c)
    conn = c
    reg_main = conn:register_object(PATH, IF_MAIN,
        GObject.Closure(function(_, sender, _, _, method, _, inv)
            if method == "CreateSession" then create_session(sender, inv)
            else inv:return_value(GLib.Variant("()")) end
        end),
        GObject.Closure(function(_, _, _, _, prop)
            if prop == "Version" then return GLib.Variant("i", 1) end
            return GLib.Variant("u", 3)   -- keyboard | pointer
        end))
    watch_owners()
end

local started = false
function M.setup(args)
    for k, v in pairs(args or {}) do cfg[k] = v end
    if started then return end
    started = true
    owner_id = Gio.bus_own_name(Gio.BusType.SESSION, BUS, Gio.BusNameOwnerFlags.NONE,
        GObject.Closure(on_bus_acquired), GObject.Closure(function() end), GObject.Closure(function() end))
    -- hot reload: release everything so the new state can own the name again
    awesome.connect_signal("exit", function()
        for id in pairs(sessions) do close_session(id) end
        vp_stop()
        if conn and reg_main then pcall(function() conn:unregister_object(reg_main) end) end
        if owner_id then pcall(Gio.bus_unown_name, owner_id) end
        conn, reg_main, owner_id = nil, nil, nil
    end)
end

-- for tests
M._keysym, M._sessions = keysym, sessions
return M
