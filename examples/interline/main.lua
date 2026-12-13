local twig = require("twig")

local lines = {
    { id = "all", name = "All lines", href = "/" },
    { id = "coast", name = "Coast", href = "/line/coast" },
    { id = "valley", name = "Valley", href = "/line/valley" },
    { id = "ridge", name = "Ridge", href = "/line/ridge" },
}

local departures = {
    { id = "c104", service = "C104", line = lines[2], destination = "Harbor Point", next_stop = "Mariner’s Quay", time = "14:06", platform = "2", status = "boarding", note = "Boarding is open at both ends of the platform." },
    { id = "v207", service = "V207", line = lines[3], destination = "Alder Junction", next_stop = "West Orchard", time = "14:14", platform = "4", status = "on-time", note = "This service stops at all Valley Line stations." },
    { id = "r312", service = "R312", line = lines[4], destination = "Summit Falls", next_stop = "Pine Crossing", time = "14:22", platform = "1", status = "delayed", note = "An earlier service is clearing the approach. Allow ten extra minutes." },
    { id = "c118", service = "C118", line = lines[2], destination = "South Jetty", next_stop = "Harbor Point", time = "14:29", platform = "2", status = "on-time", note = "This service continues along the coast after Harbor Point." },
    { id = "v223", service = "V223", line = lines[3], destination = "Meadowbrook", next_stop = "Alder Junction", time = "14:37", platform = "3", status = "on-time", note = "Change at Alder Junction for the branch to West Orchard." },
    { id = "r326", service = "R326", line = lines[4], destination = "Juniper Pass", next_stop = "Pine Crossing", time = "14:48", platform = "1", status = "on-time", note = "The last stop is Juniper Pass. This service ends before Summit Falls." },
}

local events = {
    { id = "r312", platform = "5", note = "Service R312 now leaves from platform 5.", headline = "R312 changed to platform 5" },
    { id = "c104", status = "departed", note = "Service C104 has left North Central.", headline = "C104 departed for Harbor Point" },
    { id = "r312", status = "boarding", note = "Boarding has opened on platform 5.", headline = "R312 is now boarding" },
    { id = "v207", status = "delayed", note = "Service V207 is waiting for a clear platform.", headline = "V207 is delayed at North Central" },
}

local status_labels = { boarding = "Boarding", ["on-time"] = "On time", delayed = "Delayed", departed = "Departed" }

local function render(mode, line, selected_id, phase)
    local visible = {}
    local delayed = 0
    local selected
    for _, departure in ipairs(departures) do
        local train = {}
        for key, value in pairs(departure) do train[key] = value end
        for index = 1, phase do
            local event = events[index]
            if event.id == train.id then
                train.platform = event.platform or train.platform
                train.status = event.status or train.status
                train.note = event.note
            end
        end
        if line.id == "all" or line == train.line then
            visible[#visible + 1] = train
            if train.status == "delayed" then delayed = delayed + 1 end
        end
        if train.id == selected_id then selected = train end
    end

    return twig.render("templates/interline.lsx", {
        mode = mode,
        line = line,
        lines = lines,
        departures = visible,
        delayed = delayed,
        selected = selected or (mode == "page" and visible[1]),
        phase = phase,
        events = events,
        status_labels = status_labels,
        updated = os.date("!%H:%M:%S"),
    })
end

local function fragment(request, mode, line, train)
    local signals = twig.datastar.signals(request)
    local legacy_phase = request.params.phase and request.params.phase:match("^(%d+)%.html$")
    local raw_phase = signals and signals.phase or request.query.phase or legacy_phase
    local phase = (type(raw_phase) == "number" or type(raw_phase) == "string") and math.tointeger(raw_phase)
    phase = phase and phase >= 0 and phase <= #events and phase or 0

    local html = render(mode, line, train, phase)
    if signals then
        return twig.datastar.stream(function(patch) patch(html) end)
    end
    return { body = html, headers = { ["Content-Type"] = "text/html; charset=utf-8" } }
end

twig.static("/assets", "static")

for _, line in ipairs(lines) do
    twig.get(line.href, function()
        return render("page", line, nil, 0)
    end)
    local function board(request)
        return fragment(request, "board", line)
    end
    twig.get("/fragments/board/" .. line.id, board)
    twig.get("/fragments/board/" .. line.id .. "/:phase", board)
    twig.get("/simulation/" .. line.id .. "/:train", function(self)
        local selected = self.params.train:lower()
        return twig.datastar.stream(function(patch)
            patch(render("simulation", line, selected, 0))
            for phase = 1, #events do
                patch(render("simulation", line, selected, phase), 1200)
            end
        end)
    end)
end

for _, train in ipairs(departures) do
    twig.get("/departure/" .. train.id, function()
        return render("page", lines[1], train.id, 0)
    end)
    local function detail(request)
        return fragment(request, "detail", lines[1], train.id)
    end
    twig.get("/fragments/departure/" .. train.id, detail)
    twig.get("/fragments/departure/" .. train.id .. "/:phase", detail)
end
