local twig = require("twig")

local formats = {
    { slug = "all", label = "All classes", path = "/" },
    { slug = "handbuilding", label = "Handbuilding", path = "/schedule/handbuilding" },
    { slug = "wheel", label = "Wheel throwing", path = "/schedule/wheel" },
    { slug = "glazing", label = "Glazing", path = "/schedule/glazing" },
}

local classes = {
    {
        slug = "pinch-and-coil",
        title = "Pinch & coil",
        format = formats[2],
        day = "Saturday",
        date = "Apr 10",
        time = "10:00 am–12:30 pm",
        level = "Beginner",
        capacity = "10 seats",
        summary = "Make a small vessel using two handbuilding techniques.",
        details = "Start with a pinch pot, then build up the walls with coils. We’ll use a few simple tools to join, smooth, and add texture to the clay.",
        materials = "Clay, tools, and one studio firing are included.",
    },
    {
        slug = "first-turn",
        title = "First turn",
        format = formats[3],
        day = "Sunday",
        date = "Apr 11",
        time = "1:00–4:00 pm",
        level = "Beginner",
        capacity = "6 seats",
        summary = "Learn to center clay and throw a small cylinder.",
        details = "Get comfortable at the wheel, then practice centering, opening, and pulling up a wall. The session includes time to try each step more than once.",
        materials = "Clay, wheels, and tools are provided. Bring an apron or clothes you can get muddy.",
    },
    {
        slug = "glaze-lab",
        title = "Glaze lab",
        format = formats[4],
        day = "Saturday",
        date = "Apr 17",
        time = "11:00 am–1:00 pm",
        level = "All levels",
        capacity = "8 seats",
        summary = "Layer studio glazes and make a small set of test tiles.",
        details = "Use test tiles to see how the same glaze breaks over a texture or changes when layered. We’ll label each combination so you can compare the results after firing.",
        materials = "Bisque test tiles, studio glazes, and firing are included.",
    },
}

local function schedule(active)
    local visible = {}
    for _, class in ipairs(classes) do
        if active.slug == "all" or active.slug == class.format.slug then
            visible[#visible + 1] = class
        end
    end

    return twig.render("templates/studio.lsx", {
        active = active,
        formats = formats,
        classes = visible,
    })
end

twig.static("/assets", "static")

for _, format in ipairs(formats) do
    twig.get(format.path, function()
        return schedule(format)
    end)
end

for _, class in ipairs(classes) do
    local path = "/class/" .. class.slug
    local route_name = "class." .. class.slug
    twig.get(path, function(request)
        return twig.render("templates/studio.lsx", {
            class = class,
            booked = request.query.booked == "1",
        })
    end, route_name)

    twig.post(path .. "/book", function(request)
        local name = (request.form.name or ""):match("^%s*(.-)%s*$")
        local email = (request.form.email or ""):match("^%s*(.-)%s*$")
        local errors = {}
        local name_length = utf8.len(name)
        if not name_length or name_length == 0 or name_length > 100 then
            errors.name = "Enter a name of up to 100 characters."
        end
        if #email > 254 or not email:match("^[^%s@]+@[^%s@]+%.[^%s@]+$") then
            errors.email = "Enter a valid email address."
        end
        if next(errors) then
            return {
                status = 422,
                body = twig.render("templates/studio.lsx", {
                    class = class,
                    booking = { name = name_length and name_length <= 100 and name or "", email = #email <= 254 and email or "", errors = errors },
                }),
            }
        end

        return twig.redirect(twig.url_for(route_name, nil, { booked = 1 }) .. "#booking", 303)
    end)
end
