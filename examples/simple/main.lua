local twig = require("twig")

local entries = {
    {
        slug = "notes-on-routing",
        title = "Notes on routing",
        date = "2026-10-12",
        summary = "Keeping URLs predictable and handlers small.",
        content = "Good routes map directly to the resources a reader asks for. Keep path parameters simple and handle missing items with a clear 404 response.",
    },
    {
        slug = "plain-html-first",
        title = "Plain HTML first",
        date = "2026-09-28",
        summary = "Start with semantic markup and add CSS only where it improves readability.",
        content = "A readable column width, clear headings, and sensible spacing solve most layout problems before a single container card is needed.",
    },
}

local by_slug = {}
for _, entry in ipairs(entries) do
    entry.link = "/article/" .. entry.slug
    by_slug[entry.slug] = entry
end

twig.static("/", "static")

twig.get("/", function()
    return twig.render("templates/index.lsx", {
        entries = entries,
    })
end)

twig.get("/article/:name", function(self)
    local article = by_slug[self.params.name]
    if not article then
        return {
            status = 404,
            body = twig.render("templates/not_found.lsx", {}),
        }
    end
    return twig.render("templates/article.lsx", article)
end)
