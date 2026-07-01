local twig = require("twig")
local etlua = require("etlua")

local template = etlua.compile([[
  Hello <%= name %>,
  Here are your items:
  <% for i, item in pairs(items) do %>
   * <%= item -%>
  <% end %>
]])

twig.get("/", function()
    return template({
        name = "leafo",
        items = { "Shoe", "Reflector", "Scarf" }
    })
end)
