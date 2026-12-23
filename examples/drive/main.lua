local twig = require("twig")
local site_dir = debug.getinfo(1, "S").source:match("^@(.*/)") or ""
local icons = assert(loadfile(site_dir .. "icons.lua"))()
local db = twig.db.open("drive.sqlite")

local STORAGE_QUOTA = 10 * 1024 * 1024 -- 10 MB

db:exec("PRAGMA foreign_keys = ON")

db:exec([[
    CREATE TABLE IF NOT EXISTS items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        parent_id INTEGER REFERENCES items(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('folder', 'file')),
        mime_type TEXT NOT NULL DEFAULT 'application/octet-stream',
        size INTEGER NOT NULL DEFAULT 0,
        content BLOB,
        starred INTEGER NOT NULL DEFAULT 0,
        trashed INTEGER NOT NULL DEFAULT 0,
        updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%d %H:%M', 'now'))
    )
]])

local function seed_if_empty()
    local existing = db:one("SELECT count(*) AS n FROM items")
    if existing and existing.n > 0 then return end

    local function add_folder(parent_id, name, starred, trashed, updated_at)
        local res = db:exec([[
            INSERT INTO items (parent_id, name, kind, mime_type, size, starred, trashed, updated_at)
            VALUES (?, ?, 'folder', 'inode/directory', 0, ?, ?, ?)
        ]], parent_id or twig.db.null, name, starred or 0, trashed or 0, updated_at)
        return res.last_insert_id
    end

    local function add_file(parent_id, name, mime_type, content, starred, trashed, updated_at)
        local res = db:exec([[
            INSERT INTO items (parent_id, name, kind, mime_type, size, content, starred, trashed, updated_at)
            VALUES (?, ?, 'file', ?, ?, CAST(? AS BLOB), ?, ?, ?)
        ]], parent_id or twig.db.null, name, mime_type, #content, content, starred or 0, trashed or 0, updated_at)
        return res.last_insert_id
    end

    local projects = add_folder(nil, "Projects", 1, 0, "2026-12-20 14:15")
    local design = add_folder(nil, "Design", 0, 0, "2026-12-18 11:40")
    local notes = add_folder(nil, "Notes", 0, 0, "2026-12-19 09:05")
    local q4 = add_folder(projects, "Q4 Release", 0, 0, "2026-12-21 16:30")

    add_file(nil, "Quarterly plan.md", "text/markdown", table.concat({
        "# Q1 Priorities",
        "",
        "1. Cut checkout p95 latency under 400 ms across all regions.",
        "2. Ship incremental backups for customer workspaces.",
        "3. Finish the self-serve billing migration before March 15.",
        "",
        "Owner: Operations & Platform",
    }, "\n"), 1, 0, "2026-12-22 08:45")

    add_file(nil, "Budget 2027.csv", "text/csv", table.concat({
        "Department,Q1,Q2,Q3,Q4",
        "Infrastructure,42000,44500,46000,48000",
        "Product,31000,32000,32000,33500",
        "Support,18500,19000,20000,21000",
        "Security,14000,14000,15500,15500",
    }, "\n"), 0, 0, "2026-12-21 17:10")

    add_file(projects, "Release checklist.md", "text/markdown", table.concat({
        "# Release Checklist",
        "",
        "- [x] Run database migrations against staging snapshot",
        "- [x] Verify rollback script on clean replica",
        "- [ ] Confirm alert thresholds with on-call lead",
        "- [ ] Publish changelog entry",
    }, "\n"), 1, 0, "2026-12-21 15:20")

    add_file(q4, "Rollout schedule.txt", "text/plain", table.concat({
        "09:00 UTC  Deploy EU read replicas",
        "10:30 UTC  Shift 25% of EU traffic",
        "13:00 UTC  Shift 100% of EU traffic",
        "15:00 UTC  Deploy US cluster",
    }, "\n"), 0, 0, "2026-12-21 16:32")

    add_file(design, "Tokens.json", "application/json", table.concat({
        "{",
        '  "surface": "#ffffff",',
        '  "rail": "#f8f9fa",',
        '  "ink": "#1f1f1f",',
        '  "muted": "#5f6368",',
        '  "border": "#dadce0",',
        '  "accent": "#1a73e8"',
        "}",
    }, "\n"), 0, 0, "2026-12-18 11:42")

    add_file(design, "Grid spec.svg", "image/svg+xml", table.concat({
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 360 200" width="360" height="200">',
        '  <rect width="360" height="200" fill="#f8f9fa"/>',
        '  <rect x="20" y="20" width="76" height="160" fill="#ffffff" stroke="#dadce0"/>',
        '  <rect x="112" y="20" width="228" height="32" fill="#e8f0fe" stroke="#1a73e8"/>',
        '  <rect x="112" y="64" width="228" height="116" fill="#ffffff" stroke="#dadce0"/>',
        '  <line x1="112" y1="96" x2="340" y2="96" stroke="#e8eaed"/>',
        '  <line x1="112" y1="128" x2="340" y2="128" stroke="#e8eaed"/>',
        '  <line x1="112" y1="160" x2="340" y2="160" stroke="#e8eaed"/>',
        '</svg>',
    }, "\n"), 0, 0, "2026-12-17 10:15")

    add_file(notes, "Weekly sync.md", "text/markdown", table.concat({
        "# Weekly Sync — Dec 19",
        "",
        "- Storage uploads now validate MIME types and file size.",
        "- Folder move prevents cycles into child directories.",
        "- Next week: keyboard navigation in list view.",
    }, "\n"), 0, 0, "2026-12-19 09:12")

    add_file(nil, "Old roadmap draft.txt", "text/plain",
        "Superseded by Quarterly plan.md.\n", 0, 1, "2026-11-30 14:00")
end

seed_if_empty()

local valid_views = { drive = true, starred = true, recent = true, trash = true }
local valid_sorts = { name = true, updated = true, size = true }
local valid_layouts = { list = true, grid = true }

local mime_by_ext = {
    txt = "text/plain",
    md = "text/markdown",
    markdown = "text/markdown",
    csv = "text/csv",
    json = "application/json",
    xml = "application/xml",
    html = "text/html",
    htm = "text/html",
    css = "text/css",
    js = "text/javascript",
    lua = "text/plain",
    zig = "text/plain",
    png = "image/png",
    jpg = "image/jpeg",
    jpeg = "image/jpeg",
    gif = "image/gif",
    webp = "image/webp",
    svg = "image/svg+xml",
    pdf = "application/pdf",
    zip = "application/zip",
}

local function guess_mime(filename, provided)
    if provided and provided ~= "" and provided ~= "application/octet-stream" then
        return provided:match("^%s*([^;%s]+)") or "application/octet-stream"
    end
    local ext = filename:match("%.([^%.]+)$")
    if ext then
        local mapped = mime_by_ext[ext:lower()]
        if mapped then return mapped end
    end
    return "application/octet-stream"
end

local function is_text_mime(mime)
    return mime:match("^text/")
        or mime == "application/json"
        or mime == "application/xml"
end

local function is_image_mime(mime)
    return mime == "image/png"
        or mime == "image/jpeg"
        or mime == "image/gif"
        or mime == "image/webp"
        or mime == "image/svg+xml"
end

local function clean_name(raw)
    if type(raw) ~= "string" then return nil end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if trimmed == "" then return nil end
    local len = utf8.len(trimmed)
    if not len or len == 0 or len > 120 then return nil end
    if trimmed:find("[/\\\0\r\n]") then return nil end
    if trimmed == "." or trimmed == ".." then return nil end
    return trimmed
end

local function to_int_id(val)
    if type(val) ~= "number" and type(val) ~= "string" then return nil end
    local n = math.tointeger(val)
    return n and n > 0 and n or nil
end

local function parse_view(values)
    values = values or {}
    local q = type(values.q) == "string" and utf8.len(values.q) and values.q or ""
    local q_limit = utf8.offset(q, 81)
    if q_limit then q = q:sub(1, q_limit - 1) end
    local section = valid_views[values.view] and values.view or "drive"
    local folder = section == "drive" and to_int_id(values.folder) or nil
    return {
        view = section,
        folder = folder,
        q = q,
        sort = valid_sorts[values.sort] and values.sort or "name",
        layout = valid_layouts[values.layout] and values.layout or "list",
        selected = to_int_id(values.selected),
    }
end

local function view_url(view, overrides)
    local query = {
        view = view.view ~= "drive" and view.view or nil,
        folder = view.folder,
        q = view.q ~= "" and view.q or nil,
        sort = view.sort ~= "name" and view.sort or nil,
        layout = view.layout ~= "list" and view.layout or nil,
        selected = view.selected,
    }
    if overrides then
        for k, v in pairs(overrides) do
            if v == false then
                query[k] = nil
            else
                query[k] = v
            end
        end
    end
    if query.view and query.view ~= "drive" then
        query.folder = nil
    end
    return twig.url_for("drive", nil, query)
end

local function format_bytes(bytes)
    bytes = bytes or 0
    if bytes < 1024 then return string.format("%d B", bytes) end
    if bytes < 1024 * 1024 then return string.format("%.1f KB", bytes / 1024) end
    return string.format("%.1f MB", bytes / (1024 * 1024))
end

local function storage_stats()
    local row = db:one("SELECT coalesce(sum(size), 0) AS used, count(*) FILTER (WHERE kind = 'file') AS files FROM items WHERE trashed = 0")
    local used = row and row.used or 0
    local pct = math.min(100, math.floor((used / STORAGE_QUOTA) * 100 + 0.5))
    return {
        used = used,
        quota = STORAGE_QUOTA,
        used_label = format_bytes(used),
        quota_label = format_bytes(STORAGE_QUOTA),
        percent = pct,
        files = row and row.files or 0,
    }
end

local function breadcrumbs_for(folder_id)
    local trail = {}
    local current = folder_id
    local seen = {}
    while current and not seen[current] do
        seen[current] = true
        local row = db:one("SELECT id, parent_id, name, trashed FROM items WHERE id = ? AND kind = 'folder'", current)
        if not row or row.trashed == 1 then return nil end
        table.insert(trail, 1, { id = row.id, name = row.name })
        current = row.parent_id
    end
    return trail
end

local function is_descendant(candidate_parent_id, folder_id)
    local current = candidate_parent_id
    local seen = {}
    while current and not seen[current] do
        if current == folder_id then return true end
        seen[current] = true
        local row = db:one("SELECT parent_id FROM items WHERE id = ?", current)
        current = row and row.parent_id or nil
    end
    return false
end

local function has_trashed_ancestor(item_id)
    local row = db:one("SELECT parent_id FROM items WHERE id = ?", item_id)
    local current = row and row.parent_id or nil
    local seen = {}
    while current and not seen[current] do
        seen[current] = true
        local parent = db:one("SELECT parent_id, trashed FROM items WHERE id = ?", current)
        if not parent then return false end
        if parent.trashed == 1 then return true end
        current = parent.parent_id
    end
    return false
end

local function order_clause(sort)
    if sort == "updated" then
        return "CASE WHEN kind = 'folder' THEN 0 ELSE 1 END, updated_at DESC, lower(name) ASC"
    elseif sort == "size" then
        return "CASE WHEN kind = 'folder' THEN 0 ELSE 1 END, size DESC, lower(name) ASC"
    end
    return "CASE WHEN kind = 'folder' THEN 0 ELSE 1 END, lower(name) ASC"
end

local function build_props(view, notice, error_message)
    local crumbs = {}
    if view.view == "drive" and view.folder then
        local resolved = breadcrumbs_for(view.folder)
        if resolved then
            crumbs = resolved
        else
            view.folder = nil
        end
    end

    local raw_items
    local order = order_clause(view.sort)
    if view.q ~= "" then
        local trashed_flag = view.view == "trash" and 1 or 0
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = ? AND instr(lower(name), lower(?)) > 0
            ORDER BY ]] .. order .. " LIMIT 200", trashed_flag, view.q)
    elseif view.view == "trash" then
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = 1
            ORDER BY updated_at DESC, lower(name) ASC
            LIMIT 200
        ]])
    elseif view.view == "starred" then
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = 0 AND starred = 1
            ORDER BY ]] .. order .. " LIMIT 200")
    elseif view.view == "recent" then
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = 0 AND kind = 'file'
            ORDER BY updated_at DESC, id DESC
            LIMIT 100
        ]])
    elseif view.folder then
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = 0 AND parent_id = ?
            ORDER BY ]] .. order .. " LIMIT 200", view.folder)
    else
        raw_items = db:query([[
            SELECT id, parent_id, name, kind, mime_type, size, starred, trashed, updated_at
            FROM items
            WHERE trashed = 0 AND parent_id IS NULL
            ORDER BY ]] .. order .. " LIMIT 200")
    end

    -- Hide items whose ancestor folder is trashed when viewing non-trash sections.
    local items = {}
    for _, item in ipairs(raw_items) do
        if view.view == "trash" or not has_trashed_ancestor(item.id) then
            item.size_label = item.kind == "folder" and "—" or format_bytes(item.size)
            items[#items + 1] = item
        end
    end

    local selected = nil
    if view.selected then
        local row = db:one([[
            SELECT id, parent_id, name, kind, mime_type, size, content, starred, trashed, updated_at
            FROM items WHERE id = ?
        ]], view.selected)
        if row then
            row.size_label = row.kind == "folder" and "—" or format_bytes(row.size)
            row.is_text = row.kind == "file" and is_text_mime(row.mime_type)
            row.is_image = row.kind == "file" and is_image_mime(row.mime_type)
            if row.kind == "folder" then
                local child_count = db:one("SELECT count(*) AS n FROM items WHERE parent_id = ? AND trashed = 0", row.id)
                row.child_count = child_count and child_count.n or 0
            end
            if row.is_text and row.content then
                local text = row.content
                if #text > 65536 then
                    row.preview_text = text:sub(1, 65536)
                    row.truncated = true
                else
                    row.preview_text = text
                end
            end
            selected = row
        end
    end

    local folders = db:query([[
        SELECT id, parent_id, name
        FROM items
        WHERE kind = 'folder' AND trashed = 0
        ORDER BY lower(name) ASC
    ]])
    local active_folders = {}
    for _, f in ipairs(folders) do
        if not has_trashed_ancestor(f.id) then
            active_folders[#active_folders + 1] = f
        end
    end

    local trash_count_row = db:one("SELECT count(*) AS n FROM items WHERE trashed = 1")
    return {
        view = view,
        breadcrumbs = crumbs,
        items = items,
        selected = selected,
        folders = active_folders,
        storage = storage_stats(),
        trash_count = trash_count_row and trash_count_row.n or 0,
        notice = notice,
        error_message = error_message,
        view_url = view_url,
        icons = icons,
    }
end

local function render_response(request, view, notice, error_message)
    local props = build_props(view, notice, error_message)
    if twig.datastar.signals(request) or request.headers["datastar-request"] == "true" then
        local html = twig.render("templates/storage.lsx", props)
            .. twig.render("templates/workspace.lsx", props)
        return twig.datastar.stream(function(patch)
            patch(html)
        end)
    end
    return twig.redirect(view_url(view), 303)
end

local function parse_multipart(content_type, body)
    if type(content_type) ~= "string" then return nil, "Missing Content-Type" end
    local boundary = content_type:match('boundary="([^"]+)"') or content_type:match("boundary=([^;%s]+)")
    if not boundary or boundary == "" then return nil, "Missing multipart boundary" end

    local fields = {}
    local files = {}
    local delimiter = "--" .. boundary
    local pos = 1

    while true do
        local start_pos = body:find(delimiter, pos, true)
        if not start_pos then break end
        pos = start_pos + #delimiter
        if body:sub(pos, pos + 1) == "--" then break end
        if body:sub(pos, pos + 1) == "\r\n" then
            pos = pos + 2
        elseif body:sub(pos, pos) == "\n" then
            pos = pos + 1
        end

        local header_end, sep_len = body:find("\r\n\r\n", pos, true)
        sep_len = 4
        if not header_end then
            header_end = body:find("\n\n", pos, true)
            sep_len = 2
        end
        if not header_end then break end

        local raw_headers = body:sub(pos, header_end - 1)
        local data_start = header_end + sep_len
        local next_delim = body:find("\r\n" .. delimiter, data_start, true)
        local data_end
        if next_delim then
            data_end = next_delim - 1
            pos = next_delim + 2
        else
            local lf_delim = body:find("\n" .. delimiter, data_start, true)
            if not lf_delim then break end
            data_end = lf_delim - 1
            pos = lf_delim + 1
        end

        local part_data = body:sub(data_start, data_end)
        local disp = raw_headers:match("[Cc]ontent%-[Dd]isposition:%s*([^\r\n]+)")
        if disp then
            local name = disp:match('name="([^"]*)"')
            local filename = disp:match('filename="([^"]*)"')
            local part_type = raw_headers:match("[Cc]ontent%-[Tt]ype:%s*([^\r\n]+)")
            if name then
                if filename then
                    -- Strip any client-supplied path segments.
                    local base = filename:match("([^/\\]+)$") or filename
                    files[name] = {
                        filename = base,
                        content_type = part_type and part_type:match("^%s*(.-)%s*$") or "application/octet-stream",
                        data = part_data,
                    }
                else
                    fields[name] = part_data
                end
            end
        end
    end

    return { fields = fields, files = files }
end

local function read_input(request)
    local signals = twig.datastar.signals(request)
    if signals and next(signals) ~= nil then return signals end
    return request.form
end

local function read_action_view(request, fields)
    return parse_view(fields or read_input(request))
end

local function sanitize_disposition_filename(name)
    return (name:gsub('["\\\r\n]', "_"))
end

twig.before(function(request)
    if request.method ~= "POST" then return end
    local fetch_site = request.headers["sec-fetch-site"]
    if fetch_site and fetch_site ~= "same-origin" and fetch_site ~= "none" then
        return twig.text("Forbidden cross-site request", 403)
    end
    local origin = request.headers["origin"]
    local host = request.headers["host"]
    if origin and origin ~= "" then
        local origin_host = origin:match("^https?://([^/]+)$")
        if not host or not origin_host or origin_host:lower() ~= host:lower() then
            return twig.text("Forbidden cross-origin request", 403)
        end
    end
end)

twig.static("/assets", "static")

twig.get("/", function(request)
    local signals = twig.datastar.signals(request)
    local view = parse_view(signals or request.query)
    local props = build_props(view)
    if signals then
        local html = twig.render("templates/storage.lsx", props)
            .. twig.render("templates/workspace.lsx", props)
        return twig.datastar.stream(function(patch) patch(html) end)
    end
    return twig.render("templates/page.lsx", props)
end, "drive")

twig.post("/folders", function(request)
    local input = read_input(request)
    local view = parse_view(input)
    local name = clean_name(input.folder_name or input.name)
    if not name then
        return render_response(request, view, nil, "Enter a valid folder name.")
    end

    local parent_id = view.view == "drive" and view.folder or nil
    if parent_id then
        local parent = db:one("SELECT id FROM items WHERE id = ? AND kind = 'folder' AND trashed = 0", parent_id)
        if not parent then parent_id = nil end
    end

    local res = db:exec([[
        INSERT INTO items (parent_id, name, kind, mime_type, size)
        VALUES (?, ?, 'folder', 'inode/directory', 0)
    ]], parent_id or twig.db.null, name)

    view.view = "drive"
    view.folder = parent_id
    view.selected = res.last_insert_id
    return render_response(request, view, 'Created folder "' .. name .. '".')
end)

twig.post("/files/new", function(request)
    local input = read_input(request)
    local view = parse_view(input)
    local name = clean_name(input.file_name or input.name)
    if not name then
        return render_response(request, view, nil, "Enter a valid file name.")
    end
    if not name:find("%.") then
        name = name .. ".md"
    end

    local content = type(input.content) == "string" and input.content or ""
    local stats = storage_stats()
    if stats.used + #content > STORAGE_QUOTA then
        return render_response(request, view, nil, "Not enough storage space remaining.")
    end

    local mime = guess_mime(name, nil)
    local parent_id = view.view == "drive" and view.folder or nil
    if parent_id then
        local parent = db:one("SELECT id FROM items WHERE id = ? AND kind = 'folder' AND trashed = 0", parent_id)
        if not parent then parent_id = nil end
    end

    local res = db:exec([[
        INSERT INTO items (parent_id, name, kind, mime_type, size, content)
        VALUES (?, ?, 'file', ?, ?, CAST(? AS BLOB))
    ]], parent_id or twig.db.null, name, mime, #content, content)

    view.view = "drive"
    view.folder = parent_id
    view.selected = res.last_insert_id
    return render_response(request, view, 'Created "' .. name .. '".')
end)

twig.post("/upload", function(request)
    local parsed, err = parse_multipart(request.headers["content-type"], request.body)
    if not parsed then
        return { status = 400, body = err }
    end

    local view = parse_view(parsed.fields)
    local uploaded = parsed.files.file
    if not uploaded or not uploaded.filename or uploaded.filename == "" then
        return render_response(request, view, nil, "Choose a file to upload.")
    end

    local name = clean_name(uploaded.filename)
    if not name then
        return render_response(request, view, nil, "Unsupported file name.")
    end

    local stats = storage_stats()
    if stats.used + #uploaded.data > STORAGE_QUOTA then
        return render_response(request, view, nil, "Not enough storage space remaining.")
    end

    local parent_id = view.view == "drive" and view.folder or nil
    if parent_id then
        local parent = db:one("SELECT id FROM items WHERE id = ? AND kind = 'folder' AND trashed = 0", parent_id)
        if not parent then parent_id = nil end
    end

    local mime = guess_mime(name, uploaded.content_type)
    local res = db:exec([[
        INSERT INTO items (parent_id, name, kind, mime_type, size, content)
        VALUES (?, ?, 'file', ?, ?, CAST(? AS BLOB))
    ]], parent_id or twig.db.null, name, mime, #uploaded.data, uploaded.data)

    view.view = "drive"
    view.folder = parent_id
    view.selected = res.last_insert_id
    return render_response(request, view, 'Uploaded "' .. name .. '".')
end)

twig.get("/files/:id/download", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "File not found" } end
    local file = db:one("SELECT name, mime_type, content FROM items WHERE id = ? AND kind = 'file'", id)
    if not file then return { status = 404, body = "File not found" } end

    local inline = request.query.inline == "1" and is_image_mime(file.mime_type)
    local disposition = (inline and "inline" or "attachment")
        .. '; filename="' .. sanitize_disposition_filename(file.name) .. '"'

    local headers = {
        ["Content-Type"] = file.mime_type,
        ["Content-Disposition"] = disposition,
        ["X-Content-Type-Options"] = "nosniff",
    }
    if inline then
        headers["Content-Security-Policy"] = "default-src 'none'; sandbox"
    end
    return {
        status = 200,
        body = file.content or "",
        headers = headers,
    }
end)

twig.post("/items/:id/star", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, name, starred FROM items WHERE id = ? AND trashed = 0", id)
    if not item then return { status = 404, body = "Item not found" } end

    local next_star = item.starred == 1 and 0 or 1
    db:exec("UPDATE items SET starred = ? WHERE id = ?", next_star, id)
    local view = read_action_view(request)
    local msg = next_star == 1 and ('Starred "' .. item.name .. '".') or ('Removed star from "' .. item.name .. '".')
    return render_response(request, view, msg)
end)

twig.post("/items/:id/rename", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, kind, mime_type FROM items WHERE id = ?", id)
    if not item then return { status = 404, body = "Item not found" } end

    local input = read_input(request)
    local view = parse_view(input)
    local new_name = clean_name(input.rename_to or input.name)
    if not new_name then
        return render_response(request, view, nil, "Enter a valid name.")
    end

    local next_mime = item.kind == "file" and guess_mime(new_name, nil) or "inode/directory"
    db:exec([[
        UPDATE items
        SET name = ?, mime_type = ?, updated_at = strftime('%Y-%m-%d %H:%M', 'now')
        WHERE id = ?
    ]], new_name, next_mime, id)

    view.selected = id
    return render_response(request, view, 'Renamed to "' .. new_name .. '".')
end)

twig.post("/items/:id/move", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, name, kind FROM items WHERE id = ? AND trashed = 0", id)
    if not item then return { status = 404, body = "Item not found" } end

    local input = read_input(request)
    local view = parse_view(input)
    local target = to_int_id(input.target_folder)

    if target then
        local dest = db:one("SELECT id FROM items WHERE id = ? AND kind = 'folder' AND trashed = 0", target)
        if not dest then
            return render_response(request, view, nil, "Destination folder not found.")
        end
        if item.kind == "folder" and is_descendant(target, item.id) then
            return render_response(request, view, nil, "Cannot move a folder into itself.")
        end
    end

    db:exec([[
        UPDATE items
        SET parent_id = ?, updated_at = strftime('%Y-%m-%d %H:%M', 'now')
        WHERE id = ?
    ]], target or twig.db.null, id)

    view.selected = id
    return render_response(request, view, 'Moved "' .. item.name .. '".')
end)

twig.post("/files/:id/save", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "File not found" } end
    local file = db:one("SELECT id, name, size, mime_type FROM items WHERE id = ? AND kind = 'file' AND trashed = 0", id)
    if not file or not is_text_mime(file.mime_type) then
        return { status = 404, body = "Editable text file not found" }
    end

    local input = read_input(request)
    local view = parse_view(input)
    local content = type(input.edit_content) == "string" and input.edit_content or (type(input.content) == "string" and input.content or "")

    local stats = storage_stats()
    if stats.used - file.size + #content > STORAGE_QUOTA then
        return render_response(request, view, nil, "Not enough storage space remaining.")
    end

    db:exec([[
        UPDATE items
        SET content = CAST(? AS BLOB), size = ?, updated_at = strftime('%Y-%m-%d %H:%M', 'now')
        WHERE id = ?
    ]], content, #content, id)

    view.selected = id
    return render_response(request, view, 'Saved "' .. file.name .. '".')
end)

twig.post("/items/:id/trash", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, name FROM items WHERE id = ?", id)
    if not item then return { status = 404, body = "Item not found" } end

    db:exec([[
        UPDATE items
        SET trashed = 1, starred = 0, updated_at = strftime('%Y-%m-%d %H:%M', 'now')
        WHERE id = ?
    ]], id)

    local view = read_action_view(request)
    if view.selected == id then view.selected = nil end
    if view.folder == id then view.folder = nil end
    return render_response(request, view, 'Moved "' .. item.name .. '" to Trash.')
end)

twig.post("/items/:id/restore", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, name, parent_id FROM items WHERE id = ? AND trashed = 1", id)
    if not item then return { status = 404, body = "Item not found" } end

    local parent_id = item.parent_id
    if parent_id then
        local parent = db:one("SELECT id, trashed FROM items WHERE id = ?", parent_id)
        if not parent or parent.trashed == 1 or has_trashed_ancestor(parent_id) then
            parent_id = nil
        end
    end

    db:exec([[
        UPDATE items
        SET trashed = 0, parent_id = ?, updated_at = strftime('%Y-%m-%d %H:%M', 'now')
        WHERE id = ?
    ]], parent_id or twig.db.null, id)

    local view = read_action_view(request)
    if view.selected == id then view.selected = nil end
    return render_response(request, view, 'Restored "' .. item.name .. '".')
end)

twig.post("/items/:id/delete", function(request)
    local id = to_int_id(request.params.id)
    if not id then return { status = 404, body = "Item not found" } end
    local item = db:one("SELECT id, name FROM items WHERE id = ? AND trashed = 1", id)
    if not item then return { status = 404, body = "Item not found" } end

    db:exec("DELETE FROM items WHERE id = ?", id)
    local view = read_action_view(request)
    if view.selected == id then view.selected = nil end
    return render_response(request, view, 'Deleted "' .. item.name .. '".')
end)

twig.post("/trash/empty", function(request)
    db:exec("DELETE FROM items WHERE trashed = 1")
    local view = read_action_view(request)
    view.selected = nil
    return render_response(request, view, "Trash emptied.")
end)
