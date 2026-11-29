local twig = require("twig")

local stories = {
    {
        slug = "where-the-ridge-meets-the-water",
        title = "Where the ridge meets the water",
        terrain = "Ridgeline",
        date = "October 18",
        summary = "A morning above the reservoir, waiting for the fog to lift.",
        image = "/assets/ridgeline.jpg",
        alt = "Fir trees and layers of mist above a still mountain reservoir",
        paragraphs = {
            "We reached the ridge before the lake had a color. The trees on the opposite slope were outlines, then shadows, then nothing at all as the fog moved in.",
            "The trail followed the high ground. At the first opening we put our packs down on wet granite and waited. There was no wind. Somewhere below us, a single branch fell into the water.",
            "By midmorning the clouds had lifted enough to give the reservoir an edge. We took the longer route down and stopped again wherever the trees opened up.",
        },
    },
    {
        slug = "the-tide-line",
        title = "The tide line",
        terrain = "Coast",
        date = "September 26",
        summary = "What the sea left behind on a low-tide walk.",
        paragraphs = {
            "The sand was firm enough to hold the shape of each step. Along the tide line lay kelp, split shells, and a little driftwood worn smooth at both ends.",
            "At the rock pools we leaned over the shallows until the reflected sky moved away. Small crabs backed under the stones as soon as our shadows crossed.",
            "On the walk back the tide had already erased the first stretch of footprints.",
        },
    },
    {
        slug = "under-the-cedars",
        title = "Under the cedars",
        terrain = "Forest",
        date = "September 8",
        summary = "Following an old logging road into new growth.",
        paragraphs = {
            "The old road was still wide enough to recognize, though moss had covered the gravel and young cedars had taken the middle.",
            "At a bend where a culvert had washed out, we crossed on stepping stones. The sound of moving water stayed with us well after the creek disappeared from view.",
            "We turned around at the first stand of older trees. Their trunks were wide enough to make the road seem like a narrow clearing.",
        },
    },
}

twig.static("/assets", "static")

twig.get("/", function()
    return twig.render("templates/journal.lsx", { stories = stories, featured = stories[1] })
end)

twig.get("/about", function()
    return twig.render("templates/journal.lsx", { about = true })
end)

for _, story in ipairs(stories) do
    twig.get("/journal/" .. story.slug, function()
        return twig.render("templates/journal.lsx", { story = story })
    end)
end
