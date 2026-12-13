local twig = require("twig")
local db = twig.db.open("relay.sqlite")

db:exec([[
    CREATE TABLE IF NOT EXISTS incidents (
        id INTEGER PRIMARY KEY,
        title TEXT NOT NULL,
        service TEXT NOT NULL,
        severity TEXT NOT NULL CHECK (severity IN ('critical', 'warning', 'info')),
        status TEXT NOT NULL CHECK (status IN ('open', 'acknowledged', 'resolved')),
        detail TEXT NOT NULL,
        next_step TEXT NOT NULL,
        created_at TEXT NOT NULL DEFAULT (strftime('%H:%M', 'now'))
    )
]])

db:exec([[
    INSERT OR IGNORE INTO incidents
        (id, title, service, severity, status, detail, next_step, created_at)
    VALUES
        (104, 'Checkout latency above threshold', 'Checkout API', 'critical', 'open',
         'The p95 checkout time crossed 2.4s in the EU region. Payment authorizations are still succeeding.', 'Compare the EU request trace with a healthy region and check the payment provider timing.', strftime('%H:%M', 'now', '-4 minutes')),
        (103, 'Image cache miss rate rising', 'Media edge', 'warning', 'open',
         'Cache misses increased from 8% to 31% after a media configuration change.', 'Check whether the latest configuration changed cache keys for resized images.', strftime('%H:%M', 'now', '-18 minutes')),
        (102, 'Webhook delivery backlog', 'Event router', 'warning', 'acknowledged',
         'The retry queue is 140 events deep. Delivery workers are processing the oldest events first.', 'Check the oldest queued event and confirm that the backlog is shrinking.', strftime('%H:%M', 'now', '-40 minutes')),
        (101, 'Search index caught up', 'Catalog search', 'info', 'resolved',
         'Catalog indexing has returned to its normal delay after the scheduled reindex.', 'Confirm that recently published products are visible in search.', strftime('%H:%M', 'now', '-55 minutes')),
        (100, 'Nightly export recovered', 'Data export', 'info', 'resolved',
         'The export completed on its second attempt and the destination has the expected file.', 'Confirm that the file checksum matches the export manifest.', strftime('%H:%M', 'now', '-87 minutes'))
]])

local drills = {
    latency = {
        label = "Checkout latency",
        title = "Checkout p95 above 3 seconds",
        service = "Checkout API",
        severity = "critical",
        detail = "Synthetic checkout requests in the EU region exceeded the 3s threshold across three samples.",
        next_step = "Compare checkout traces across regions and isolate the slowest span.",
        stages = {
            "Collecting checkout samples",
            "Verifying the p95 threshold breach",
            "Grouping samples into one incident",
        },
    },
    cache = {
        label = "Cache degradation",
        title = "Cache hit rate below 70%",
        service = "Media edge",
        severity = "warning",
        detail = "Synthetic requests for resized images fell below the 70% cache hit target.",
        next_step = "Check cache keys and time-to-live settings for affected image variants.",
        stages = {
            "Sampling image requests",
            "Comparing hit rate against the baseline",
            "Grouping misses into one incident",
        },
    },
}

local states = { all = true, open = true, acknowledged = true, resolved = true }
local severities = { all = true, critical = true, warning = true, info = true }

local function filters(values)
    local query = type(values.q) == "string" and utf8.len(values.q) and values.q or ""
    local limit = utf8.offset(query, 81)
    if limit then query = query:sub(1, limit - 1) end
    return {
        q = query,
        state = states[values.state] and values.state or "all",
        severity = severities[values.severity] and values.severity or "all",
        incident = (type(values.incident) == "number" or type(values.incident) == "string")
            and math.tointeger(values.incident) or nil,
    }
end

local function board(view)
    local items = db:query([[
        SELECT * FROM incidents
        WHERE (? = 'all' OR status = ?)
          AND (? = 'all' OR severity = ?)
          AND (instr(lower(title), lower(?)) > 0 OR instr(lower(service), lower(?)) > 0)
        ORDER BY id DESC
        LIMIT 50
    ]], view.state, view.state, view.severity, view.severity, view.q, view.q)
    local selected = view.incident and view.incident > 0
        and db:one("SELECT * FROM incidents WHERE id = ?", view.incident) or items[1]
    local counts = db:one([[
        SELECT count(*) FILTER (WHERE status = 'open') AS open,
            count(*) FILTER (WHERE status = 'acknowledged') AS acknowledged,
            count(*) FILTER (WHERE status = 'resolved') AS resolved
        FROM incidents
    ]])
    return { items = items, selected = selected, counts = counts, view = view }
end

local function patch_board(view, notice)
    local props = board(view)
    props.notice = notice
    local html = twig.render("templates/counts.lsx", props.counts) .. twig.render("templates/board.lsx", props)
    return twig.datastar.stream(function(patch) patch(html) end)
end

local function incident_url(view)
    return twig.url_for("desk", nil, view)
end

twig.static("/assets", "static")

twig.get("/", function(request)
    local signals = twig.datastar.signals(request)
    local view = filters(signals or request.query)
    if signals then return patch_board(view) end
    return twig.render("templates/page.lsx", board(view))
end, "desk")

local next_status = { acknowledge = "acknowledged", resolve = "resolved", reopen = "open" }
local required_status = { acknowledge = "open", resolve = "acknowledged", reopen = "resolved" }
local status_notice = { acknowledge = "Incident acknowledged.", resolve = "Incident resolved.", reopen = "Incident reopened." }

twig.post("/incidents/:id/:action", function(request)
    local id = math.tointeger(request.params.id)
    local action = request.params.action
    if not id or not next_status[action] then return { status = 404, body = "Unknown incident action" } end

    local change = db:exec("UPDATE incidents SET status = ? WHERE id = ? AND status = ?",
        next_status[action], id, required_status[action])
    if change.changes == 0 and not db:one("SELECT id FROM incidents WHERE id = ?", id) then
        return { status = 404, body = "Unknown incident" }
    end

    local signals = twig.datastar.signals(request)
    local view = filters(signals or request.form)
    view.incident = id
    if signals then
        return patch_board(view, change.changes == 1 and status_notice[action] or "The incident was already updated.")
    end
    return twig.redirect(incident_url(view), 303)
end)

local function open_incident(drill)
    local result = db:exec([[
        INSERT INTO incidents (title, service, severity, status, detail, next_step)
        VALUES (?, ?, ?, 'open', ?, ?)
    ]], drill.title, drill.service, drill.severity, drill.detail, drill.next_step)
    return result.last_insert_id
end

twig.post("/drill", function(request)
    local signals = twig.datastar.signals(request)
    local drill = drills[(signals or request.form).drill] or drills.latency
    if not signals then
        return twig.redirect(incident_url({ incident = open_incident(drill) }), 303)
    end

    return twig.datastar.stream(function(patch)
        local function render(step, incident)
            return twig.render("templates/drill.lsx", { drill = drill, step = step, incident = incident })
        end
        -- Each stage flushes while the request is still open. SQLite is only
        -- touched at completion, so the stream never sleeps in a transaction.
        patch(render(1))
        for step = 2, #drill.stages do
            patch(render(step), 950)
        end
        local id = open_incident(drill)
        patch(render(#drill.stages + 1, id), 650)
    end)
end)
