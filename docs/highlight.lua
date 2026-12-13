local M = {}

local html_escapes = {
    ["&"] = "&amp;",
    ["<"] = "&lt;",
    [">"] = "&gt;",
    ['"'] = "&quot;",
    ["'"] = "&#39;",
}

local function escape_html(text)
    return (text:gsub([=[[&<>"']]=], html_escapes))
end

local function emit(out, kind, text)
    if text == "" then
        return
    end
    local escaped = escape_html(text)
    if kind then
        out[#out + 1] = '<span class="tok-' .. kind .. '">' .. escaped .. "</span>"
    else
        out[#out + 1] = escaped
    end
end

local lua_keywords = {
    ["and"] = true,
    ["break"] = true,
    ["do"] = true,
    ["else"] = true,
    ["elseif"] = true,
    ["end"] = true,
    ["for"] = true,
    ["function"] = true,
    ["goto"] = true,
    ["if"] = true,
    ["in"] = true,
    ["local"] = true,
    ["not"] = true,
    ["or"] = true,
    ["repeat"] = true,
    ["return"] = true,
    ["then"] = true,
    ["until"] = true,
    ["while"] = true,
}

local lua_constants = {
    ["true"] = true,
    ["false"] = true,
    ["nil"] = true,
}

local void_elements = {
    area = true,
    base = true,
    br = true,
    col = true,
    embed = true,
    hr = true,
    img = true,
    input = true,
    link = true,
    meta = true,
    param = true,
    source = true,
    track = true,
    wbr = true,
}

local function match_long_bracket(src, pos)
    if src:byte(pos) ~= 91 then -- '['
        return nil
    end
    local i = pos + 1
    while src:byte(i) == 61 do -- '='
        i = i + 1
    end
    if src:byte(i) ~= 91 then -- '['
        return nil
    end
    local eq_count = i - pos - 1
    local close = "]" .. string.rep("=", eq_count) .. "]"
    local close_start, close_end = src:find(close, i + 1, true)
    if close_end then
        return close_end + 1
    end
    return #src + 1
end

local function scan_quoted_string(src, pos)
    local quote = src:byte(pos)
    local len = #src
    local i = pos + 1
    while i <= len do
        local b = src:byte(i)
        if b == 92 then -- '\'
            i = i + 2
        elseif b == quote then
            return i + 1
        elseif b == 10 then -- '\n'
            return i
        else
            i = i + 1
        end
    end
    return len + 1
end

local function scan_lua_number(src, pos)
    local len = #src
    if src:sub(pos, pos + 1):lower() == "0x" then
        local _, e = src:find("^0[xX][%x]+%.?[%x]*", pos)
        if not e then
            _, e = src:find("^0[xX]%.?[%x]+", pos)
        end
        if e then
            local _, pe = src:find("^[pP][+-]?%d+", e + 1)
            return (pe or e) + 1
        end
    end
    local _, e = src:find("^%d+%.%d+", pos)
    if not e then
        _, e = src:find("^%d+%.?", pos)
    end
    if not e then
        _, e = src:find("^%.%d+", pos)
    end
    if not e then
        return nil
    end
    -- Do not consume the dot of a `..` operator after an integer.
    if src:byte(e) == 46 and src:byte(e + 1) == 46 then
        e = e - 1
    end
    local _, ee = src:find("^[eE][+-]?%d+", e + 1)
    e = ee or e
    if e < pos then
        return nil
    end
    return math.min(e + 1, len + 1)
end

local function emit_lua_line_comment(out, text)
    -- Highlight LuaLS annotations like `---@class` / `---@field`.
    local prefix, tag, rest = text:match("^(%-%-%-%s*)(@[%a_][%w_%-]*)(.*)$")
    if prefix then
        emit(out, "comment", prefix)
        emit(out, "tag", tag)
        emit(out, "comment", rest)
    else
        emit(out, "comment", text)
    end
end

local scan_lua
local scan_lsx_element

local function is_lsx_start(src, pos)
    if src:byte(pos) ~= 60 then -- '<'
        return false
    end
    local next_b = src:byte(pos + 1)
    if not next_b then
        return false
    end
    if next_b == 62 then -- '<>'
        return true
    end
    if src:sub(pos, pos + 8):lower() == "<!doctype" then
        return true
    end
    if (next_b >= 65 and next_b <= 90) or (next_b >= 97 and next_b <= 122) then
        return true
    end
    return false
end

local function emit_tag_name(out, name)
    local first = name:byte(1)
    if first and first >= 65 and first <= 90 then
        emit(out, "type", name)
    else
        emit(out, "tag", name)
    end
end

local function scan_lsx_children(src, pos, out, closing_tag)
    local len = #src
    while pos <= len do
        local b = src:byte(pos)
        if b == 60 then -- '<'
            if src:sub(pos, pos + 1) == "</" then
                if closing_tag == "" and src:sub(pos, pos + 2) == "</>" then
                    emit(out, "punct", "</>")
                    return pos + 3
                end
                local name_start = pos + 2
                local _, name_end = src:find("^[%a][%w_%-]*", name_start)
                if name_end then
                    local close_name = src:sub(name_start, name_end)
                    local ws_end = src:find("[^ \t\r\n]", name_end + 1) or (len + 1)
                    if src:byte(ws_end) == 62 then -- '>'
                        emit(out, "punct", "</")
                        emit_tag_name(out, close_name)
                        if ws_end > name_end + 1 then
                            emit(out, nil, src:sub(name_end + 1, ws_end - 1))
                        end
                        emit(out, "punct", ">")
                        pos = ws_end + 1
                        if closing_tag == close_name then
                            return pos
                        end
                    else
                        emit(out, nil, "<")
                        pos = pos + 1
                    end
                else
                    emit(out, nil, "<")
                    pos = pos + 1
                end
            elseif src:sub(pos, pos + 3) == "<!--" then
                local _, c_end = src:find("-->", pos + 4, true)
                local next_pos = c_end and (c_end + 1) or (len + 1)
                emit(out, "comment", src:sub(pos, next_pos - 1))
                pos = next_pos
            elseif is_lsx_start(src, pos) then
                pos = scan_lsx_element(src, pos, out)
            else
                emit(out, nil, "<")
                pos = pos + 1
            end
        elseif b == 123 then -- '{'
            emit(out, "punct", "{")
            pos = scan_lua(src, pos + 1, out, true, true)
        else
            local next_special = src:find("[<{]", pos)
            local next_pos = next_special or (len + 1)
            emit(out, nil, src:sub(pos, next_pos - 1))
            pos = next_pos
        end
    end
    return pos
end

scan_lsx_element = function(src, pos, out)
    local len = #src

    -- Fragment: <> ... </>
    if src:sub(pos, pos + 1) == "<>" then
        emit(out, "punct", "<>")
        return scan_lsx_children(src, pos + 2, out, "")
    end

    -- Doctype: <!DOCTYPE html>
    if src:sub(pos, pos + 8):lower() == "<!doctype" then
        local gt = src:find(">", pos + 9, true)
        if gt then
            emit(out, "punct", "<")
            emit(out, "tag", src:sub(pos + 1, gt - 1))
            emit(out, "punct", ">")
            return gt + 1
        end
        emit(out, "tag", src:sub(pos))
        return len + 1
    end

    -- Opening tag: <name ...>
    local _, name_end = src:find("^[%a][%w_%-]*", pos + 1)
    if not name_end then
        emit(out, "punct", "<")
        return pos + 1
    end

    local tag_name = src:sub(pos + 1, name_end)
    emit(out, "punct", "<")
    emit_tag_name(out, tag_name)
    pos = name_end + 1

    local self_closing = false
    while pos <= len do
        local ws_start, ws_end = src:find("^[ \t\r\n]+", pos)
        if ws_end then
            emit(out, nil, src:sub(ws_start, ws_end))
            pos = ws_end + 1
        end
        if pos > len then
            return pos
        end

        if src:sub(pos, pos + 1) == "/>" then
            emit(out, "punct", "/>")
            pos = pos + 2
            self_closing = true
            break
        elseif src:byte(pos) == 62 then -- '>'
            emit(out, "punct", ">")
            pos = pos + 1
            break
        end

        local attr_start, attr_end = src:find("^[%a_:][%w_:%-]*", pos)
        if attr_end then
            emit(out, "attr", src:sub(attr_start, attr_end))
            pos = attr_end + 1

            local aws_s, aws_e = src:find("^[ \t\r\n]+", pos)
            if aws_e then
                emit(out, nil, src:sub(aws_s, aws_e))
                pos = aws_e + 1
            end

            if src:byte(pos) == 61 then -- '='
                emit(out, "punct", "=")
                pos = pos + 1

                local vws_s, vws_e = src:find("^[ \t\r\n]+", pos)
                if vws_e then
                    emit(out, nil, src:sub(vws_s, vws_e))
                    pos = vws_e + 1
                end

                local vb = src:byte(pos)
                if vb == 34 or vb == 39 then -- '"' or "'"
                    local str_end = scan_quoted_string(src, pos)
                    emit(out, "string", src:sub(pos, str_end - 1))
                    pos = str_end
                elseif vb == 123 then -- '{'
                    emit(out, "punct", "{")
                    pos = scan_lua(src, pos + 1, out, true, true)
                end
            end
        else
            emit(out, nil, src:sub(pos, pos))
            pos = pos + 1
        end
    end

    if self_closing or void_elements[tag_name:lower()] then
        return pos
    end

    return scan_lsx_children(src, pos, out, tag_name)
end

scan_lua = function(src, pos, out, allow_lsx, stop_on_close_brace)
    local len = #src
    local brace_depth = 0
    local expr_start = true

    while pos <= len do
        local b = src:byte(pos)

        -- Whitespace
        if b == 32 or b == 9 or b == 10 or b == 13 then
            local _, ws_end = src:find("^[ \t\r\n]+", pos)
            emit(out, nil, src:sub(pos, ws_end))
            pos = ws_end + 1

        -- Comments: --[[...]] or --...
        elseif b == 45 and src:byte(pos + 1) == 45 then
            local long_end = match_long_bracket(src, pos + 2)
            if long_end then
                emit(out, "comment", src:sub(pos, long_end - 1))
                pos = long_end
            else
                local nl = src:find("\n", pos + 2, true)
                local next_pos = nl or (len + 1)
                emit_lua_line_comment(out, src:sub(pos, next_pos - 1))
                pos = next_pos
            end

        -- Long bracket strings: [[...]] or [=[...]=]
        elseif b == 91 and (src:byte(pos + 1) == 91 or src:byte(pos + 1) == 61) then
            local long_end = match_long_bracket(src, pos)
            if long_end then
                emit(out, "string", src:sub(pos, long_end - 1))
                pos = long_end
                expr_start = false
            else
                emit(out, "punct", "[")
                pos = pos + 1
                expr_start = true
            end

        -- Quoted strings
        elseif b == 34 or b == 39 then
            local str_end = scan_quoted_string(src, pos)
            emit(out, "string", src:sub(pos, str_end - 1))
            pos = str_end
            expr_start = false

        -- Embedded LSX tags at expression-start positions
        elseif allow_lsx and expr_start and b == 60 and is_lsx_start(src, pos) then
            pos = scan_lsx_element(src, pos, out)
            expr_start = false

        -- Braces (tracking interpolation close for LSX `{ ... }`)
        elseif b == 123 then -- '{'
            brace_depth = brace_depth + 1
            emit(out, "punct", "{")
            pos = pos + 1
            expr_start = true
        elseif b == 125 then -- '}'
            emit(out, "punct", "}")
            pos = pos + 1
            if stop_on_close_brace and brace_depth == 0 then
                return pos
            end
            if brace_depth > 0 then
                brace_depth = brace_depth - 1
            end
            expr_start = false

        -- Identifiers, keywords, constants, function names
        elseif (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
            local _, id_end = src:find("^[%a_][%w_]*", pos)
            local word = src:sub(pos, id_end)
            if lua_keywords[word] then
                emit(out, "keyword", word)
                expr_start = (word ~= "end" and word ~= "break")
            elseif lua_constants[word] then
                emit(out, "number", word)
                expr_start = false
            else
                -- Check if this identifier is immediately called as a function.
                local after = src:find("[^ \t]", id_end + 1)
                local next_b = after and src:byte(after)
                local is_call = next_b == 40 -- '('
                    or next_b == 34 -- '"'
                    or next_b == 39 -- "'"
                    or (next_b == 91 and (src:byte(after + 1) == 91 or src:byte(after + 1) == 61))
                emit(out, is_call and "function" or nil, word)
                expr_start = false
            end
            pos = id_end + 1

        -- Numbers
        elseif (b >= 48 and b <= 57) or (b == 46 and src:byte(pos + 1) and src:byte(pos + 1) >= 48 and src:byte(pos + 1) <= 57) then
            local num_end = scan_lua_number(src, pos)
            if num_end then
                emit(out, "number", src:sub(pos, num_end - 1))
                pos = num_end
                expr_start = false
            else
                emit(out, "punct", ".")
                pos = pos + 1
                expr_start = true
            end

        -- Multi-character operators and punctuation
        elseif src:sub(pos, pos + 2) == "..." then
            emit(out, "punct", "...")
            pos = pos + 3
            expr_start = false
        elseif src:sub(pos, pos + 1):match("^[%.=~<>/:][%.=<>/:]$")
            and (
                src:sub(pos, pos + 1) == ".."
                or src:sub(pos, pos + 1) == "=="
                or src:sub(pos, pos + 1) == "~="
                or src:sub(pos, pos + 1) == "<="
                or src:sub(pos, pos + 1) == ">="
                or src:sub(pos, pos + 1) == "//"
                or src:sub(pos, pos + 1) == "<<"
                or src:sub(pos, pos + 1) == ">>"
                or src:sub(pos, pos + 1) == "::"
            )
        then
            emit(out, "punct", src:sub(pos, pos + 1))
            pos = pos + 2
            expr_start = true
        else
            local ch = src:sub(pos, pos)
            emit(out, "punct", ch)
            pos = pos + 1
            expr_start = (ch ~= ")" and ch ~= "]")
        end
    end

    return pos
end

local shell_keywords = {
    ["if"] = true,
    ["then"] = true,
    ["else"] = true,
    ["elif"] = true,
    ["fi"] = true,
    ["for"] = true,
    ["in"] = true,
    ["do"] = true,
    ["done"] = true,
    ["while"] = true,
    ["until"] = true,
    ["case"] = true,
    ["esac"] = true,
    ["export"] = true,
    ["local"] = true,
    ["return"] = true,
}

local function highlight_sh(src, out)
    local len = #src
    local pos = 1
    local expect_cmd = true

    while pos <= len do
        local b = src:byte(pos)

        if b == 10 or b == 13 then
            local _, e = src:find("^[\r\n]+", pos)
            emit(out, nil, src:sub(pos, e))
            pos = e + 1
            expect_cmd = true
        elseif b == 32 or b == 9 then
            local _, e = src:find("^[ \t]+", pos)
            emit(out, nil, src:sub(pos, e))
            pos = e + 1
        elseif b == 35 then -- '#'
            local nl = src:find("\n", pos, true)
            local next_pos = nl or (len + 1)
            emit(out, "comment", src:sub(pos, next_pos - 1))
            pos = next_pos
        elseif b == 34 or b == 39 then -- '"' or "'"
            local str_end = scan_quoted_string(src, pos)
            emit(out, "string", src:sub(pos, str_end - 1))
            pos = str_end
            expect_cmd = false
        elseif b == 36 then -- '$'
            local _, e = src:find("^%${[^}]+}", pos)
            if not e then
                _, e = src:find("^%$[%a_][%w_]*", pos)
            end
            if not e then
                e = pos
            end
            emit(out, "attr", src:sub(pos, e))
            pos = e + 1
            expect_cmd = false
        elseif src:sub(pos, pos + 1) == "&&" or src:sub(pos, pos + 1) == "||" then
            emit(out, "punct", src:sub(pos, pos + 1))
            pos = pos + 2
            expect_cmd = true
        elseif b == 124 or b == 59 or b == 38 then -- '|', ';', '&'
            emit(out, "punct", src:sub(pos, pos))
            pos = pos + 1
            expect_cmd = true
        elseif b == 91 or b == 93 or b == 40 or b == 41 or b == 60 or b == 62 then -- [ ] ( ) < >
            emit(out, "punct", src:sub(pos, pos))
            pos = pos + 1
        elseif b == 45 then -- '-'
            local _, e = src:find("^[^ \t\r\n%[%]%(%)<>|;&\"']+", pos)
            e = e or pos
            local tok = src:sub(pos, e)
            if tok == "--" then
                emit(out, "punct", tok)
            else
                emit(out, "tag", tok)
            end
            pos = e + 1
            expect_cmd = false
        else
            local _, e = src:find("^[^ \t\r\n%[%]%(%)<>|;&\"']+", pos)
            e = e or pos
            local word = src:sub(pos, e)
            if expect_cmd then
                local env_key, env_val = word:match("^([%a_][%w_]*)=(.*)$")
                if env_key then
                    emit(out, "attr", env_key)
                    emit(out, "punct", "=")
                    emit(out, "string", env_val)
                elseif shell_keywords[word] then
                    emit(out, "keyword", word)
                    expect_cmd = (word ~= "fi" and word ~= "done" and word ~= "esac")
                else
                    emit(out, "function", word)
                    expect_cmd = false
                end
            else
                emit(out, nil, word)
            end
            pos = e + 1
        end
    end
end

local function highlight_json(src, out)
    local len = #src
    local pos = 1

    while pos <= len do
        local b = src:byte(pos)
        if b == 32 or b == 9 or b == 10 or b == 13 then
            local _, e = src:find("^[ \t\r\n]+", pos)
            emit(out, nil, src:sub(pos, e))
            pos = e + 1
        elseif b == 34 then -- '"'
            local str_end = scan_quoted_string(src, pos)
            local after = src:find("[^ \t\r\n]", str_end)
            local is_key = after and src:byte(after) == 58 -- ':'
            emit(out, is_key and "tag" or "string", src:sub(pos, str_end - 1))
            pos = str_end
        elseif b == 123 or b == 125 or b == 91 or b == 93 or b == 58 or b == 44 then
            emit(out, "punct", src:sub(pos, pos))
            pos = pos + 1
        elseif b == 45 or (b >= 48 and b <= 57) then
            local _, e = src:find("^%-?%d+", pos)
            if e then
                local _, fe = src:find("^%.%d+", e + 1)
                e = fe or e
                local _, ee = src:find("^[eE][+-]?%d+", e + 1)
                e = ee or e
                emit(out, "number", src:sub(pos, e))
                pos = e + 1
            else
                emit(out, nil, src:sub(pos, pos))
                pos = pos + 1
            end
        else
            local _, e = src:find("^[%a]+", pos)
            if e then
                local word = src:sub(pos, e)
                if word == "true" or word == "false" or word == "null" then
                    emit(out, "number", word)
                else
                    emit(out, nil, word)
                end
                pos = e + 1
            else
                emit(out, nil, src:sub(pos, pos))
                pos = pos + 1
            end
        end
    end
end

local function emit_ini_value(out, value)
    local pos = 1
    local len = #value
    while pos <= len do
        local spec_s, spec_e = value:find("%%[%a%%]", pos)
        if not spec_s then
            emit(out, "string", value:sub(pos))
            break
        end
        if spec_s > pos then
            emit(out, "string", value:sub(pos, spec_s - 1))
        end
        emit(out, "number", value:sub(spec_s, spec_e))
        pos = spec_e + 1
    end
end

local function highlight_ini(src, out)
    local pos = 1
    local len = #src
    while pos <= len do
        local nl = src:find("\n", pos, true)
        local line_end = nl and (nl - 1) or len
        local line = src:sub(pos, line_end)

        local lead, rest = line:match("^([ \t]*)(.*)$")
        emit(out, nil, lead)

        if rest == "" then
            -- empty line
        elseif rest:sub(1, 1) == "#" or rest:sub(1, 1) == ";" then
            emit(out, "comment", rest)
        elseif rest:sub(1, 1) == "[" then
            local close = rest:find("]", 2, true)
            if close then
                emit(out, "punct", "[")
                emit(out, "tag", rest:sub(2, close - 1))
                emit(out, "punct", "]")
                emit(out, nil, rest:sub(close + 1))
            else
                emit(out, "tag", rest)
            end
        else
            local eq = rest:find("=", 1, true)
            if eq then
                local key = rest:sub(1, eq - 1)
                local val = rest:sub(eq + 1)
                emit(out, "attr", key)
                emit(out, "punct", "=")
                emit_ini_value(out, val)
            else
                emit(out, nil, rest)
            end
        end

        if nl then
            emit(out, nil, "\n")
            pos = nl + 1
        else
            break
        end
    end
end

function M.highlight(code, lang)
    if type(code) ~= "string" then
        return ""
    end
    local out = {}
    if lang == "lua" then
        scan_lua(code, 1, out, false, false)
    elseif lang == "lsx" then
        scan_lua(code, 1, out, true, false)
    elseif lang == "html" then
        scan_lsx_children(code, 1, out, nil)
    elseif lang == "sh" or lang == "bash" or lang == "shell" then
        highlight_sh(code, out)
    elseif lang == "json" then
        highlight_json(code, out)
    elseif lang == "ini" or lang == "systemd" then
        highlight_ini(code, out)
    else
        emit(out, nil, code)
    end
    return table.concat(out)
end

return M
