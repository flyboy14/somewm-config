-- Fallback window icons for apps that don't send one (e.g. Tilix on Wayland:
-- no icon, app_id "tilix", desktop file com.gexperts.Tilix). The icon is
-- taken from the matching .desktop file's Icon= and resolved in the icon
-- theme, so the taskbar and the Win+Tab switcher show it.
--   require("iconfix").setup { theme = "zafiro-dark", size = 128 }
local gears = require("gears")
local lgi   = require("lgi")
local cairo = lgi.cairo

local M = { theme = "zafiro-dark", size = 128 }

local index      -- lowercased key -> Icon= value
local surfaces = {}   -- icon name -> cairo surface (kept alive: c.icon gets its native pointer)

local function app_dirs()
    local dirs = {}
    local home = os.getenv("XDG_DATA_HOME") or (os.getenv("HOME") .. "/.local/share")
    dirs[#dirs + 1] = home .. "/applications"
    for d in (os.getenv("XDG_DATA_DIRS") or "/usr/local/share:/usr/share"):gmatch("[^:]+") do
        dirs[#dirs + 1] = d .. "/applications"
    end
    return dirs
end

local function build_index()
    index = {}
    for _, dir in ipairs(app_dirs()) do
        local p = io.popen("ls -1 " .. require("ui").shq(dir) .. " 2>/dev/null")
        for name in p:lines() do
            local base = name:match("^(.+)%.desktop$")
            local f = base and io.open(dir .. "/" .. name)
            if f then
                local icon, wmclass
                for line in f:lines() do
                    if line:match("^%[") and line ~= "[Desktop Entry]" then break end
                    icon = icon or line:match("^Icon=(.+)$")
                    wmclass = wmclass or line:match("^StartupWMClass=(.+)$")
                end
                f:close()
                if icon then
                    local keys = { base:lower(), base:match("([^.]+)$"):lower() }
                    if wmclass then keys[#keys + 1] = wmclass:lower() end
                    for _, k in ipairs(keys) do
                        if index[k] == nil then index[k] = icon end   -- first dir wins (user overrides)
                    end
                end
            end
        end
        p:close()
    end
end

local themes
local function find_path(name)
    if name:sub(1, 1) == "/" then return gears.filesystem.file_readable(name) and name or nil end
    if not themes then
        local it = require("menubar.icon_theme")
        themes = { it(M.theme), it("hicolor") }
    end
    for _, t in ipairs(themes) do
        local p = t:find_icon_path(name, M.size)
        if p then return p end
    end
    for _, ext in ipairs { ".png", ".svg", ".xpm" } do
        local p = "/usr/share/pixmaps/" .. name .. ext
        if gears.filesystem.file_readable(p) then return p end
    end
end

-- SVGs are rendered at M.size (a plain load gives their small natural size).
local function render(path)
    if path:match("%.svg$") then
        local ok, surf = pcall(function()
            local Rsvg = lgi.require("Rsvg", "2.0")
            local h = Rsvg.Handle.new_from_file(path)
            local s = cairo.ImageSurface.create(cairo.Format.ARGB32, M.size, M.size)
            h:render_document(cairo.Context(s), Rsvg.Rectangle { x = 0, y = 0, width = M.size, height = M.size })
            return s
        end)
        if ok and surf then return surf end
    end
    return gears.surface.load_uncached_silently(path, false)
end

local function icon_for(name)
    if surfaces[name] == nil then
        local path = find_path(name)
        surfaces[name] = path and render(path) or false
    end
    return surfaces[name] or nil
end

local function fix(c)
    if not c.valid or c.icon then return end
    if not index then build_index() end
    for _, k in ipairs { c.class, c.instance } do
        if k and k ~= "" then
            local s = icon_for(index[k:lower()] or k)
            if s then c.icon = s._native; return end
        end
    end
end

function M.setup(args)
    for k, v in pairs(args or {}) do M[k] = v end
    client.connect_signal("request::manage", fix)
    client.connect_signal("property::class", fix)   -- Wayland app_id can arrive after manage
    for _, c in ipairs(client.get()) do fix(c) end
end

return M
