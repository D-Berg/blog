local twig = require("twig")

local function svg(body, extra_class)
    local cls = extra_class and ("icon " .. extra_class) or "icon"
    return twig.raw(
        '<svg class="' .. cls .. '" viewBox="0 0 20 20" width="16" height="16" fill="none" '
            .. 'stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" '
            .. 'aria-hidden="true">' .. body .. '</svg>'
    )
end

local icons = {}

icons.drive = svg('<path d="M3 5.5A1.5 1.5 0 0 1 4.5 4h11A1.5 1.5 0 0 1 17 5.5v9A1.5 1.5 0 0 1 15.5 16h-11A1.5 1.5 0 0 1 3 14.5v-9Z"/><path d="M3 11.5h14"/><circle cx="13.5" cy="13.75" r="0.6" fill="currentColor" stroke="none"/>')
icons.folder = svg('<path d="M2.5 5.5A1.5 1.5 0 0 1 4 4h3.6l1.7 1.8H16A1.5 1.5 0 0 1 17.5 7.3v7.2A1.5 1.5 0 0 1 16 16H4a1.5 1.5 0 0 1-1.5-1.5v-9Z"/>', "icon-folder")
icons.folder_plus = svg('<path d="M2.5 5.5A1.5 1.5 0 0 1 4 4h3.6l1.7 1.8H16A1.5 1.5 0 0 1 17.5 7.3v7.2A1.5 1.5 0 0 1 16 16H4a1.5 1.5 0 0 1-1.5-1.5v-9Z"/><path d="M10 8.8v4.4M7.8 11h4.4"/>')
icons.file = svg('<path d="M5 3.5A1.5 1.5 0 0 1 6.5 2h4.9L15.5 6.1v10.4A1.5 1.5 0 0 1 14 18H6.5A1.5 1.5 0 0 1 5 16.5v-13Z"/><path d="M11.2 2v4.3h4.3"/>')
icons.text = svg('<path d="M5 3.5A1.5 1.5 0 0 1 6.5 2h4.9L15.5 6.1v10.4A1.5 1.5 0 0 1 14 18H6.5A1.5 1.5 0 0 1 5 16.5v-13Z"/><path d="M11.2 2v4.3h4.3M7.5 10h5M7.5 13h3.5"/>')
icons.image = svg('<rect x="3" y="4" width="14" height="12" rx="1.5"/><circle cx="7.5" cy="8" r="1.1"/><path d="m3.5 14 4-3.8 2.8 2.6 2.2-2 4 3.2"/>')
icons.file_plus = svg('<path d="M5 3.5A1.5 1.5 0 0 1 6.5 2h4.9L15.5 6.1v10.4A1.5 1.5 0 0 1 14 18H6.5A1.5 1.5 0 0 1 5 16.5v-13Z"/><path d="M11.2 2v4.3h4.3M10 9.5v4.4M7.8 11.7h4.4"/>')
icons.upload = svg('<path d="M10 13.5V4.2M6.5 7.5 10 4l3.5 3.5M3.5 14v1.5A1.5 1.5 0 0 0 5 17h10a1.5 1.5 0 0 0 1.5-1.5V14"/>')
icons.download = svg('<path d="M10 4v9.3M6.5 10 10 13.5 13.5 10M3.5 14v1.5A1.5 1.5 0 0 0 5 17h10a1.5 1.5 0 0 0 1.5-1.5V14"/>')
icons.star = svg('<path d="m10 3.1 2.1 4.2 4.7.7-3.4 3.3.8 4.6L10 13.7l-4.2 2.2.8-4.6-3.4-3.3 4.7-.7L10 3.1Z"/>')
icons.star_filled = svg('<path fill="currentColor" d="m10 3.1 2.1 4.2 4.7.7-3.4 3.3.8 4.6L10 13.7l-4.2 2.2.8-4.6-3.4-3.3 4.7-.7L10 3.1Z"/>', "icon-starred")
icons.clock = svg('<circle cx="10" cy="10" r="6.8"/><path d="M10 6.2V10l2.6 1.5"/>')
icons.trash = svg('<path d="M3.8 5.5h12.4M7.8 5.5V4a1 1 0 0 1 1-1h2.4a1 1 0 0 1 1 1v1.5M5.3 5.5l.7 10.2A1.4 1.4 0 0 0 7.4 17h5.2a1.4 1.4 0 0 0 1.4-1.3l.7-10.2"/>')
icons.search = svg('<circle cx="9" cy="9" r="5.5"/><path d="m13.2 13.2 3.3 3.3"/>')
icons.list = svg('<path d="M3.5 5.5h13M3.5 10h13M3.5 14.5h13"/>')
icons.grid = svg('<rect x="3.5" y="3.5" width="5.2" height="5.2" rx="1"/><rect x="11.3" y="3.5" width="5.2" height="5.2" rx="1"/><rect x="3.5" y="11.3" width="5.2" height="5.2" rx="1"/><rect x="11.3" y="11.3" width="5.2" height="5.2" rx="1"/>')
icons.close = svg('<path d="m5.5 5.5 9 9m0-9-9 9"/>')

function icons.for_item(item)
    if item.kind == "folder" then return icons.folder end
    if item.mime_type and item.mime_type:match("^image/") then return icons.image end
    if item.mime_type and (item.mime_type:match("^text/") or item.mime_type == "application/json") then
        return icons.text
    end
    return icons.file
end

return icons
