local twig = require("twig")

twig.static("/", "static")

twig.get("/", function()
    return twig.render("templates/index.lsx", {
        entries = {},
        is_debug = false
    })
end)


twig.route("/efjij", "deji", function()
    return twig.render("templates/index.lsx", {
        entries = {},
        is_debug = false
    })
end)

twig.get("/article/:name", function(self)
    return twig.render("templates/article.lsx", {
        name = self.params.name
    })
end)
