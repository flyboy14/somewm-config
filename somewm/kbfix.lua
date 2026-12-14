-- Layout-independent hotkeys (us,ru).
--
-- Under the ru layout letter keys produce Cyrillic keysyms, so bindings
-- written as awful.key({ modkey }, "q", ...) never fire. install() wraps
-- awful.key.new so every letter / punctuation key is bound by its physical
-- keycode ("#24" for q) instead: all hotkeys, in every module, now and later,
-- work in both layouts. Must be required before any awful.key is created.
--
-- latin(key) maps a Cyrillic keysym back to the us key in the same position,
-- for keygrabbers that compare keysym names (use it for Ctrl/Alt shortcuts
-- only, so plain typing still yields Cyrillic text).
local M = {}

-- us keysym -> X keycode (evdev + 8), standard pc105 positions
local CODES = {
    q=24, w=25, e=26, r=27, t=28, y=29, u=30, i=31, o=32, p=33,
    a=38, s=39, d=40, f=41, g=42, h=43, j=44, k=45, l=46,
    z=52, x=53, c=54, v=55, b=56, n=57, m=58,
    grave=49, bracketleft=34, bracketright=35, semicolon=47, apostrophe=48,
    comma=59, period=60, slash=61, backslash=51,
    -- minus/equal and digits are the same keysyms in ru; keycodes anyway
    minus=20, equal=21,
}
M.CODES = CODES

local function to_code(k)
    if type(k) ~= "string" then return k end
    local c = CODES[k] or (#k == 1 and CODES[k:lower()])
    return c and ("#" .. c) or k
end

-- Cyrillic keysym (name or UTF-8 char) -> us keysym in the same position
local RU = {
    shorti="q", tse="w", u="e", ka="r", ie="t", en="y", ghe="u", sha="i",
    shcha="o", ze="p", ha="bracketleft", hardsign="bracketright",
    ef="a", yeru="s", ve="d", a="f", pe="g", er="h", o="j", el="k", de="l",
    zhe="semicolon", e="apostrophe",
    ya="z", che="x", es="c", em="v", i="b", te="n", softsign="m",
    be="comma", yu="period", io="grave",
}
local RU_CHARS = {
    ["й"]="q", ["ц"]="w", ["у"]="e", ["к"]="r", ["е"]="t", ["н"]="y", ["г"]="u", ["ш"]="i",
    ["щ"]="o", ["з"]="p", ["х"]="bracketleft", ["ъ"]="bracketright",
    ["ф"]="a", ["ы"]="s", ["в"]="d", ["а"]="f", ["п"]="g", ["р"]="h", ["о"]="j", ["л"]="k", ["д"]="l",
    ["ж"]="semicolon", ["э"]="apostrophe",
    ["я"]="z", ["ч"]="x", ["с"]="c", ["м"]="v", ["и"]="b", ["т"]="n", ["ь"]="m",
    ["б"]="comma", ["ю"]="period", ["ё"]="grave",
}
local UPPER = {}
if utf8 then   -- guard: a load error here would break every hotkey
    for k, v in pairs(RU_CHARS) do
        local ok, up = pcall(function() return utf8.char(utf8.codepoint(k) - 32) end)
        if ok then UPPER[up] = v end
    end
    UPPER["Ё"] = "grave"
end

function M.latin(key)
    if type(key) ~= "string" then return key end
    local name = key:match("^Cyrillic_(.+)$")
    if name then
        local l = RU[name:lower()]
        if l and name ~= name:lower() and #l == 1 then return l:upper() end
        return l or key
    end
    return RU_CHARS[key] or UPPER[key] or key
end

local installed = false
function M.install()
    if installed then return end
    installed = true
    local akey = require("awful.key")
    local orig = akey.new
    akey.new = function(args, keycode, ...)
        if keycode ~= nil then
            keycode = to_code(keycode)              -- positional form
        elseif type(args) == "table" and args.key then
            args.key = to_code(args.key)            -- table form
        end
        return orig(args, keycode, ...)
    end

    -- F1 help: show "q", not "#24"
    local ok, hp = pcall(require, "awful.hotkeys_popup.widget")
    if ok and hp and hp.labels then
        for name, code in pairs(CODES) do
            if not hp.labels["#" .. code] then
                hp.labels["#" .. code] = #name == 1 and name or ({
                    grave="`", bracketleft="[", bracketright="]", semicolon=";", apostrophe="'",
                    comma=",", period=".", slash="/", backslash="\\", minus="-", equal="=",
                })[name] or name
            end
        end
    end
end

return M
