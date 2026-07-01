local twig = require("twig")

twig.route("/", "GET", function()
    print("ROOOT GOT CALLED")
    return "<html><h1><body>hello from root</h1></body></html>"
end)


twig.get("/article/:name", function(self)
    print("article GOT CALLED")
    return twig.render("templats/hello.lsx", {
        name = self.params.name
    })
end)
--
-- twig.route("/article/:name", function(self)
--     return "article_name:" .. self.params.name
-- end)
