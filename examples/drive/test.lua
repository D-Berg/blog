---@type Twig.TestClient
local client = ...

local function extract_selected_id(location)
    assert(type(location) == "string", "expected redirect location")
    local id = location:match("selected=(%d+)")
    assert(id, "expected selected=<id> in " .. location)
    return tonumber(id)
end

-- 1. Seeded root listing renders folders, files, and storage bar.
local home = client:get("/")
assert(home.status == 200)
assert(home.body:find("Projects", 1, true))
assert(home.body:find("Quarterly plan.md", 1, true))
assert(home.body:find("of 10.0 MB used", 1, true))

-- 2. Search and grid layout work.
local search = client:get("/?q=Budget&layout=grid")
assert(search.status == 200)
assert(search.body:find("Budget 2027.csv", 1, true))
assert(not search.body:find("Quarterly plan.md", 1, true))
assert(search.body:find('class="grid-view"', 1, true))

-- 3. Create a folder and verify cycle protection on move.
local mk = client:post("/folders", { form = { name = "Temp Test Folder" } })
assert(mk.status == 303)
local folder_id = extract_selected_id(mk.headers.location)

local self_move = client:post("/items/" .. folder_id .. "/move", {
    headers = { ["Datastar-Request"] = "true" },
    form = { target_folder = tostring(folder_id) },
})
assert(self_move.status == 200)
assert(self_move.body:find("Cannot move a folder into itself.", 1, true))

-- 4. Upload a binary file via multipart/form-data and download it byte-for-byte.
local binary_payload = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\255test-bytes"
local boundary = "----TwigDriveTestBoundary98765"
local multipart = table.concat({
    "--" .. boundary,
    'Content-Disposition: form-data; name="folder"',
    "",
    tostring(folder_id),
    "--" .. boundary,
    'Content-Disposition: form-data; name="file"; filename="pixel.png"',
    "Content-Type: image/png",
    "",
    binary_payload,
    "--" .. boundary .. "--",
    "",
}, "\r\n")

local up = client:post("/upload", {
    headers = { ["Content-Type"] = "multipart/form-data; boundary=" .. boundary },
    body = multipart,
})
assert(up.status == 303)
local file_id = extract_selected_id(up.headers.location)

local dl = client:get("/files/" .. file_id .. "/download")
assert(dl.status == 200)
assert(dl.body == binary_payload, "binary upload/download mismatch")
assert(dl.headers["content-type"] == "image/png")
assert(dl.headers["content-disposition"]:find('attachment; filename="pixel.png"', 1, true))

-- Inline image preview adds sandbox CSP header.
local inline = client:get("/files/" .. file_id .. "/download?inline=1")
assert(inline.status == 200)
assert(inline.headers["content-disposition"]:find("inline;", 1, true))
assert(inline.headers["content-security-policy"] == "default-src 'none'; sandbox")

-- 5. Create a text document, edit it, star it, rename it, move it, trash & restore & delete.
local doc = client:post("/files/new", { form = { name = "scratch" } })
assert(doc.status == 303)
local doc_id = extract_selected_id(doc.headers.location)

local saved = client:post("/files/" .. doc_id .. "/save", {
    form = { content = "Updated document body\nLine 2\n" },
})
assert(saved.status == 303)

local doc_dl = client:get("/files/" .. doc_id .. "/download")
assert(doc_dl.status == 200)
assert(doc_dl.body == "Updated document body\nLine 2\n")

local starred = client:post("/items/" .. doc_id .. "/star", { form = {} })
assert(starred.status == 303)
local starred_view = client:get("/?view=starred")
assert(starred_view.status == 200)
assert(starred_view.body:find("scratch.md", 1, true))

local renamed = client:post("/items/" .. doc_id .. "/rename", { form = { name = "renamed.md" } })
assert(renamed.status == 303)
local moved = client:post("/items/" .. doc_id .. "/move", { form = { target_folder = tostring(folder_id) } })
assert(moved.status == 303)

local in_folder = client:get("/?folder=" .. folder_id)
assert(in_folder.status == 200)
assert(in_folder.body:find("renamed.md", 1, true))
assert(in_folder.body:find("pixel.png", 1, true))

-- 6. Trash, restore, then permanently delete temporary items (cascades children).
local trashed = client:post("/items/" .. folder_id .. "/trash", { form = {} })
assert(trashed.status == 303)

local trash_view = client:get("/?view=trash")
assert(trash_view.status == 200)
assert(trash_view.body:find("Temp Test Folder", 1, true))

local restored = client:post("/items/" .. folder_id .. "/restore", { form = {} })
assert(restored.status == 303)
local root_after_restore = client:get("/")
assert(root_after_restore.body:find("Temp Test Folder", 1, true))

-- Clean up temporary folder (trash + permanent delete cascades files inside it).
assert(client:post("/items/" .. folder_id .. "/trash", { form = {} }).status == 303)
assert(client:post("/items/" .. folder_id .. "/delete", { form = {} }).status == 303)
assert(client:get("/files/" .. file_id .. "/download").status == 404)
assert(client:get("/files/" .. doc_id .. "/download").status == 404)

-- 7. Cross-site / cross-origin POST requests are rejected (CSRF protection).
local csrf_fetch = client:post("/trash/empty", {
    headers = { ["Sec-Fetch-Site"] = "cross-site" },
    form = {},
})
assert(csrf_fetch.status == 403)

local csrf_origin = client:post("/trash/empty", {
    headers = { ["Origin"] = "https://evil.example" },
    form = {},
})
assert(csrf_origin.status == 403)
