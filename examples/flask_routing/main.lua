local twig = require("twig")

local function escape(text)
    return (text:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
end

twig.get("/", function()
    return [[<!doctype html>
<html lang="en"><meta charset="utf-8"><title>Hello, World!</title>
<h1>Hello, World!</h1>
<ul>
    <li><a href="/hello">A second GET route</a></li>
    <li><a href="/user/ada">A route with a username</a></li>
    <li><a href="/error">Trigger a Lua error</a></li>
</ul>
<form action="/hello" method="post"><button type="submit">Send a POST to /hello</button></form>
</html>]]
end)

twig.get("/hello", function()
    return "<!doctype html><title>GET /hello</title><p>Hello from GET /hello.</p>"
end)

twig.post("/hello", function()
    return "<!doctype html><title>POST /hello</title><p>Hello from POST /hello.</p>"
end)

twig.get("/user/:username", function(request)
    local username = escape(request.params.username)
    return "<!doctype html><title>User profile</title><h1>User " .. username .. "</h1>"
end)

---@return string
local function buildGreeting()
    error("This greeting failed on purpose.")
end

twig.get("/error", function()
    local greeting = buildGreeting()
    return greeting
end)
