local twig = require("twig")

local site_dir = debug.getinfo(1, "S").source:match("^@(.*/)") or ""
local content = assert(loadfile(site_dir .. "content.lua"))()
local highlight = assert(loadfile(site_dir .. "highlight.lua"))()

local function highlight_page(page)
    for _, section in ipairs(page.sections) do
        for _, block in ipairs(section.blocks) do
            if block.kind == "code" then
                block.highlighted = highlight.highlight(block.code, block.lang)
            elseif block.kind == "api" then
                block.highlighted_signature = highlight.highlight(block.signature, "lua")
            end
        end
    end
end

twig.static("/assets", "static")

local function render_page(page)
    local article = twig.render("templates/page.lsx", { page = page })
    return twig.render("templates/layout.lsx", {
        title = page.path == "/" and page.title or (page.title .. " — Twig"),
        description = page.summary,
        groups = content.groups,
        active_path = page.path,
        sections = page.sections,
        prev_page = page.prev,
        next_page = page.next,
        body_html = article,
    })
end

for _, page in ipairs(content.pages) do
    local html
    twig.get(page.path, function()
        -- Documentation pages depend only on this Lua state's site revision.
        if not html then
            highlight_page(page)
            html = render_page(page)
        end
        return html
    end)
end

twig.get("/search", function(request)
    local query = (request.query.q or ""):match("^%s*(.-)%s*$")
    local results = content.search(query)
    local body = twig.render("templates/search.lsx", {
        mode = "page",
        query = query,
        results = results,
    })
    return twig.render("templates/layout.lsx", {
        title = query ~= "" and ("Search: " .. query .. " — Twig") or "Search — Twig",
        description = "Search the Twig documentation.",
        groups = content.groups,
        active_path = "/search",
        query = query,
        sections = {},
        body_html = body,
    })
end)

twig.get("/search/results", function(request)
    local signals = twig.datastar.signals(request)
    local signal_q = signals and signals.q
    local raw_query = request.query.q or ""
    if type(signal_q) == "string" then
        raw_query = signal_q
    end
    local query = raw_query:match("^%s*(.-)%s*$")
    local results = content.search(query)
    local html = twig.render("templates/search.lsx", {
        mode = "live",
        query = query,
        results = results,
    })
    if signals then
        return twig.datastar.stream(function(patch)
            patch(html)
        end)
    end
    return {
        body = html,
        headers = { ["Content-Type"] = "text/html; charset=utf-8" },
    }
end)
