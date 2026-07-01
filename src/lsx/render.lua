-- Embedded BHP runtime for the Zig example executable.
--
-- This file is loaded with @embedFile from src/main.zig. It is a compact port of
-- ../bhp/lua/bhp.lua: it knows how to render the Lua tables emitted by LSX
-- transpiler into an HTML string.
--
-- The Go version exposes more helpers. This file intentionally keeps only the
-- pieces needed by the examples: rendering, bhp.expand, and a package searcher
-- that calls back into Zig to load .lsx modules.
bhp = { _sources = {} }

-- HTML void elements cannot have children in HTML syntax. The renderer uses
-- this table to decide whether an empty element needs a closing tag.
local void = {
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

-- Accumulate output as chunks in a Lua table and concat once at the end. This
-- avoids repeatedly reallocating one large string while rendering nested trees.
local function add(out, value)
    out[#out + 1] = value
end

-- Render one BHP node recursively.
--
-- Node shapes come from src/transpile.zig and match ../bhp/lua/bhp.lua:
--
--   { type = "html", name = "p", atts = {...}, children = {...} }
--   { type = "fragment", children = {...} }
--   { type = "source", file = "...", start, end }
--   { type = "doctype" }
--
-- Plain strings/numbers render as text. Booleans and nil render to nothing,
-- which lets Lua expressions like `condition and <p>...</p>` drop out cleanly.
-- Plain array tables render as fragments, so JSX-like children can use
-- `{ rows }` instead of `{ bhp.expand(rows) }`.
local function renderRec(node, out)
    if node == nil then return end
    if type(node) ~= "table" then
        if type(node) ~= "boolean" then add(out, tostring(node)) end
        return
    end

    if node.type == "custom" then
        -- Capitalized LSX tags transpile to custom nodes. Their `func` receives
        -- the attributes and children tables, returns another node, and that
        -- returned node is rendered in place.
        renderRec(node.func(node.atts, node.children), out)
    elseif node.type == "html" then
        add(out, "<")
        add(out, node.name)
        for att, value in pairs(node.atts) do
            -- Attribute order follows Lua table iteration and is therefore not
            -- stable. This matches the original renderer's use of `pairs`.
            add(out, " ")
            if type(value) == "string" then
                -- Keep escaping behavior compatible with BHP: only double
                -- quotes are escaped inside attribute values.
                add(out, att)
                add(out, "=\"")
                add(out, (value:gsub('"', "&quot;")))
                add(out, "\"")
            elseif type(value) == "boolean" then
                -- Boolean true becomes a bare HTML attribute. False is omitted.
                if value then add(out, att) end
            elseif type(value) == "number" then
                -- Numbers are rendered as quoted attribute values.
                add(out, att)
                add(out, "=\"")
                add(out, tostring(value))
                add(out, "\"")
            elseif type(value) == "table" then
                -- Class tables are a convenience: { "a", "b" } renders as
                -- class="a b". Other attributes reject table values for now.
                if att ~= "class" then error("only class can use table values") end
                add(out, att)
                add(out, "=\"")
                for i, class in ipairs(value) do
                    if i > 1 then add(out, " ") end
                    add(out, class)
                end
                add(out, "\"")
            else
                error("unknown attribute type " .. type(value))
            end
        end
        add(out, ">")
        -- The transpiler records `children.len` because Lua arrays can contain
        -- nils; relying only on #children would truncate after the first nil.
        local len = node.children.len or #node.children
        for i = 1, len do renderRec(node.children[i], out) end
        if len > 0 or not void[node.name] then
            add(out, "</")
            add(out, node.name)
            add(out, ">")
        end
    elseif node.type == "fragment" then
        -- Fragments render their children directly with no wrapper element.
        local len = node.children.len or #node.children
        for i = 1, len do renderRec(node.children[i], out) end
    elseif node.type == "source" then
        -- Text nodes are represented by byte offsets into the original LSX
        -- source. Zig registers each source file in bhp._sources before running
        -- the generated Lua chunk.
        local raw = bhp._sources[node.file]
        if not raw then error("missing source file " .. tostring(node.file)) end
        add(out, raw:sub(node[1] + 1, node[2]))
    elseif node.type == "doctype" then
        -- Only <!DOCTYPE html> is currently supported by the transpiler.
        add(out, "<!DOCTYPE html>")
    elseif node.type == nil then
        for i = 1, #node do renderRec(node[i], out) end
    else
        error("unknown lsx node type " .. tostring(node.type))
    end
end

-- Public renderer entry point called from Zig after the page chunk returns its
-- node tree. Returns a single HTML string.
function bhp.render(node)
    local out = {}
    renderRec(node, out)
    return table.concat(out)
end

-- Helper kept for explicit fragment creation. Plain child arrays also render as
-- fragments directly.
function bhp.expand(nodes)
    return { type = "fragment", children = nodes }
end

-- Insert a custom package searcher near the front of Lua's require chain. The
-- actual filesystem lookup/transpilation is implemented in Zig because it needs
-- access to the Zig transpiler and allocator.
table.insert(package.searchers, 2, function(name)
    local loader, err = zig_require_lsx(name)
    if loader then return loader end
    return err
end)
