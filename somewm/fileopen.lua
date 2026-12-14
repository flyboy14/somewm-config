-- fileopen.lua: open folders in the RUNNING Worker instead of a new one.
--   require("fileopen").open(path)
-- Worker has no remote control (no CLI flag, D-Bus or socket), so when a
-- Worker window exists it is raised and driven like a user would: Ctrl+L
-- (Worker's "Edit path" hotkey, active panel), End + Backspaces to clear the
-- field (typed text is appended otherwise), the path, Enter. Keys are sent by
-- keycode on the US layout (the xkb group is switched to 0 while typing and
-- restored after). No Worker running, or a path that can't be typed (non-ASCII),
-- → a new Worker at that path, as before.
-- ~/.local/bin/worker-open relays folder opens from other apps here
-- (worker.desktop override: Exec=worker-open %f).
local awful = require("awful")
local gears = require("gears")

local M = {}
local cfg = {
    class      = "^[Ww]orker$",
    command    = { "worker" },
    focus_wait = 1.5,    -- s to wait for the raised window to get focus
    settle     = 0.15,   -- s between Ctrl+L and typing (Worker opens the field)
    clear      = 400,    -- Backspaces: longer than any realistic path
}

-- US-layout xkb keycodes (evdev + 8) for printable ASCII; true = needs Shift
local KC = {}
local function map(chars, shifted, first, codes)
    for i = 1, #chars do
        KC[chars:sub(i, i)] = { codes and codes[i] or (first + i - 1), shifted }
    end
end
map("1234567890", false, 10); map("!@#$%^&*()", true, 10)
map("qwertyuiop", false, 24); map("QWERTYUIOP", true, 24)
map("asdfghjkl", false, 38);  map("ASDFGHJKL", true, 38)
map("zxcvbnm", false, 52);    map("ZXCVBNM", true, 52)
map("-=[];'`\\,./", false, 0, { 20, 21, 34, 35, 47, 48, 49, 51, 59, 60, 61 })
map("_+{}:\"~|<>?", true, 0, { 20, 21, 34, 35, 47, 48, 49, 51, 59, 60, 61 })
KC[" "] = { 65, false }
local K = { ctrl = 37, shift = 50, l = 46, ["end"] = 115, backspace = 22, enter = 36 }

local function tap(code)
    root.fake_input("key_press", code)
    root.fake_input("key_release", code)
end

local function typeable(s)
    for i = 1, #s do if not KC[s:sub(i, i)] then return false end end
    return true
end

local function type_text(s)
    for i = 1, #s do
        local k = KC[s:sub(i, i)]
        if k[2] then root.fake_input("key_press", K.shift) end
        tap(k[1])
        if k[2] then root.fake_input("key_release", K.shift) end
    end
end

local function find_worker()
    local best
    for _, c in ipairs(client.get()) do
        if c.valid and (c.class or ""):match(cfg.class) then
            -- prefer the most recently focused one
            if not best then best = c end
            if c == client.focus then return c end
        end
    end
    for _, c in ipairs(awful.client.focus.history.list) do
        if c.valid and (c.class or ""):match(cfg.class) then return c end
    end
    return best
end

local function spawn_new(path)
    local argv = gears.table.clone(cfg.command)
    argv[#argv + 1] = path
    pcall(function() require("workspaces").note_launch() end)
    awful.spawn(argv)
end

local function drive(c, path)
    local prev_group = awesome.xkb_get_layout_group and awesome.xkb_get_layout_group()
    if prev_group and prev_group ~= 0 then require("osd").kbd_quiet(); awesome.xkb_set_layout_group(0) end
    root.fake_input("key_press", K.ctrl); tap(K.l); root.fake_input("key_release", K.ctrl)
    gears.timer.start_new(cfg.settle, function()
        if client.focus ~= c then return false end   -- user moved on: don't type elsewhere
        tap(K["end"])
        for _ = 1, cfg.clear do tap(K.backspace) end
        type_text(path)
        tap(K.enter)
        if prev_group and prev_group ~= 0 then
            gears.timer.start_new(0.2, function() require("osd").kbd_quiet(); awesome.xkb_set_layout_group(prev_group); return false end)
        end
        return false
    end)
end

function M.open(path)
    path = tostring(path or ""):gsub("^file://", "")
    if path == "" then return "empty" end
    local c = find_worker()
    if not c or not typeable(path) then
        spawn_new(path)
        return "spawned"
    end
    if c.minimized then c.minimized = false end
    c:activate { context = "run_or_raise", raise = true, switch_to_tag = true }
    -- type only once the window really has keyboard focus
    local waited = 0
    gears.timer {
        timeout = 0.05, autostart = true, call_now = false,
        callback = function(t)
            waited = waited + 0.05
            if not c.valid then t:stop(); return end
            if client.focus == c then
                t:stop()
                drive(c, path)
            elseif waited >= cfg.focus_wait then
                t:stop()
                spawn_new(path)   -- couldn't focus it: don't type into another window
            end
        end,
    }
    return "queued"
end

function M.setup(args) for k, v in pairs(args or {}) do cfg[k] = v end end

return M
