local twig = require("twig")

local function greeting(name)
    -- LSX renders interpolated strings as HTML. Escape the route input first.
    local escaped = name:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" })
    return twig.render("templates/hello.lsx", { name = escaped })
end

twig.static("/static", "static")

twig.get("/", function()
    return greeting("World")
end)

twig.get("/hello/:name", function(request)
    return greeting(request.params.name)
end)

twig.get("/template-error", function()
    return twig.render("templates/missing.lsx")
end)
