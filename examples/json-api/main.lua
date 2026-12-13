local twig = require("twig")

twig.get("/items/:id", function(request)
    return twig.json({
        id = request.params.id,
        tags = twig.json.array(),
        note = twig.json.null,
    })
end)

twig.post("/items/preview", function(request)
    local content_type = request.headers["content-type"] or ""
    if content_type:lower():match("^%s*([^;%s]+)") ~= "application/json" then
        return twig.json({ error = "Expected application/json" }, 415)
    end

    local item, err = twig.json.decode(request.body)
    if err then
        return twig.json({ error = "Malformed JSON" }, 400)
    end
    if type(item) ~= "table" or type(item.name) ~= "string" or not item.name:find("%S") then
        return twig.json({ error = "Name is required" }, 422)
    end

    return twig.json({ name = item.name })
end)
