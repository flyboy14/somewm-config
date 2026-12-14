-- Text helpers for somewm widgets.
local M = {}

-- somewm lays text out with Clay, which wraps ONLY at spaces/newlines
-- (textbox wrap="word_char"/"char" are ignored). One unbreakable token (URL,
-- path, hash) then sets the minimum width and the box overflows. softbreak()
-- inserts a real space inside long tokens: after a URL-ish separator once
-- `soft` chars have run, or unconditionally at `hard`. Markup tags and
-- &entities; are left intact.
local SEP = { ["/"]=true, ["?"]=true, ["="]=true, ["."]=true, ["_"]=true,
              ["-"]=true, [","]=true, [":"]=true, ["@"]=true }

function M.softbreak(s, soft, hard)
    if type(s) ~= "string" or s == "" then return s end
    soft, hard = soft or 16, hard or 32
    local out, run, in_tag, in_ent = {}, 0, false, false
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        out[#out+1] = ch
        if in_tag then
            if ch == ">" then in_tag = false end
        elseif ch == "<" then
            in_tag = true
        elseif ch:match("^%s$") then
            run, in_ent = 0, false
        else
            if ch == "&" then in_ent = true end
            run = run + 1
            if in_ent then
                if ch == ";" then in_ent = false end
            elseif (run >= soft and SEP[ch]) or run >= hard then
                out[#out+1] = " "
                run = 0
            end
        end
    end
    return table.concat(out)
end

-- Cap a (possibly markup) string to max_lines lines / max_chars bytes. When
-- cutting, tags are stripped (a cut tag would break the markup) and the cut
-- lands on whitespace so &entities; stay whole; "…" marks the cut.
function M.truncate(s, max_lines, max_chars)
    if type(s) ~= "string" then return s end
    local lines, n, cut = {}, 0, false
    for line in (s .. "\n"):gmatch("(.-)\n") do
        n = n + 1
        if n > max_lines then cut = true break end
        lines[n] = line
    end
    if not cut and #s <= max_chars then return s end
    local t = table.concat(lines, "\n"):gsub("<[^>]*>", "")
    if #t > max_chars then
        t = t:sub(1, max_chars):match("^(.*)%s") or t:sub(1, max_chars)
    end
    return t .. " …"
end

-- True when s parses as Pango markup. Plain text with stray "<", ">" or "&"
-- (Prometheus/Slack "<http://...>" links) is not markup: escape it before
-- softbreak, which would otherwise skip the "<...>" span as a tag.
function M.is_markup(s)
    if type(s) ~= "string" then return false end
    local ok, res = pcall(function()
        return require("lgi").Pango.parse_markup(s, -1, 0)
    end)
    return ok and res and true or false
end

-- Text ready for set_markup: valid markup kept, anything else escaped.
function M.as_markup(s)
    if type(s) ~= "string" or s == "" or M.is_markup(s) then return s end
    return (s:gsub("[&<>'\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;",
        ["'"] = "&apos;", ['"'] = "&quot;" }))
end

return M
