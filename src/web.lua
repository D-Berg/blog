local M = {}

local function encode(value)
    return (value:gsub("[^A-Za-z0-9._~-]", function(byte)
        return ("%%%02X"):format(byte:byte())
    end))
end

local function query_string(fields)
    assert(type(fields) == "table", "expected a table of query or form fields")
    local keys = {}
    for key, value in next, fields do
        assert(type(key) == "string", "expected a string field name")
        local kind = type(value)
        assert(kind == "string" or kind == "number" or kind == "boolean", "expected a string, number, or boolean field value")
        keys[#keys + 1] = key
    end
    table.sort(keys)
    local pairs = {}
    for i, key in ipairs(keys) do
        pairs[i] = encode(key) .. "=" .. encode(tostring(fields[key]))
    end
    return table.concat(pairs, "&")
end

local function path_segment(value)
    assert(value ~= "." and value ~= "..", "dot segments are invalid route parameters")
    return encode(value)
end

function M.url_builder(pattern_for)
    return function(name, params, query)
        if type(name) ~= "string" then
            error("expected a string route name in `twig.url_for(name, ...)`", 2)
        end
        local pattern, err = pattern_for(name)
        if not pattern then
            error(err, 2)
        end
        params = params == nil and {} or params
        assert(type(params) == "table", "expected a table of route parameters")
        local path, used = {}, {}
        for part in pattern:gmatch("[^/]+") do
            local segment = part
            local prefix = segment:sub(1, 1)
            if prefix == ":" or prefix == "*" then
                local key = segment:sub(2)
                local value = rawget(params, key)
                assert(type(value) == "string" or type(value) == "number", "missing or invalid route parameter " .. key)
                value = tostring(value)
                assert(value ~= "", "empty route parameter " .. key)
                used[key] = true
                if prefix == "*" then
                    assert(value:sub(1, 1) ~= "/" and value:sub(-1) ~= "/" and not value:find("//", 1, true),
                        "expected a slash-separated wildcard value with no empty segments")
                    segment = value:gsub("[^/]+", path_segment)
                else
                    segment = path_segment(value)
                end
            end
            path[#path + 1] = segment
        end
        for key in next, params do
            assert(used[key], "unexpected route parameter " .. tostring(key))
        end
        local url = "/" .. table.concat(path, "/")
        if #path > 0 and pattern:sub(-1) == "/" then url = url .. "/" end
        if query ~= nil then
            local encoded = query_string(query)
            if encoded ~= "" then url = url .. "?" .. encoded end
        end
        return url
    end
end

function M.redirect(location, status)
    assert(type(location) == "string" and location ~= "" and not location:find("[%z\1-\32\127]"),
        "expected a non-empty redirect location without whitespace or control characters")
    status = status == nil and 302 or status
    assert(status == 301 or status == 302 or status == 303 or status == 307 or status == 308,
        "expected a redirect status of 301, 302, 303, 307, or 308")
    return { status = status, headers = { Location = location } }
end

function M.test_client(send)
    local client = {}
    function client:request(method, target, options)
        options = options or {}
        assert(type(method) == "string" and method:match("^[A-Z]+$"), "expected an uppercase HTTP method")
        local body = options.body
        if options.form ~= nil then
            assert(body == nil, "supply either form fields or a request body")
            body = query_string(options.form)
        end
        assert(body == nil or type(body) == "string", "expected a string request body")

        local discarded_body = false
        for redirects = 0, 10 do
            assert(type(target) == "string" and target:match("^/") and not target:match("^//")
                and not target:find("[%z\1-\32\127\\]"), "expected a site-relative request target")
            target = target:match("^[^#]*")
            local wire = { method .. " " .. target .. " HTTP/1.1", "Connection: close" }
            local has_host, has_content_type = false, false
            for name, value in next, options.headers or {} do
                assert(type(name) == "string" and name:match("^[!#$%%&'*+.^_`|~%w-]+$"), "invalid request header name")
                assert(type(value) == "string" and not value:find("[%z\1-\8\10-\31\127]"), "invalid request header value")
                local lower = name:lower()
                assert(lower ~= "content-length" and lower ~= "transfer-encoding" and lower ~= "connection" and lower ~= "expect",
                    "the test client manages request framing")
                if lower == "host" then has_host = true end
                if lower == "content-type" then has_content_type = true end
                if not discarded_body or (lower ~= "content-type" and lower ~= "content-encoding") then
                    wire[#wire + 1] = name .. ": " .. value
                end
            end
            if not has_host then wire[#wire + 1] = "Host: localhost" end
            if body ~= nil then
                wire[#wire + 1] = "Content-Length: " .. #body
                if options.form ~= nil and not has_content_type then
                    wire[#wire + 1] = "Content-Type: application/x-www-form-urlencoded"
                end
            end
            local response = send(table.concat(wire, "\r\n") .. "\r\n\r\n" .. (body or ""))
            local status = response.status
            local location = response.headers.location
            if not options.follow_redirects or not location or
                (status ~= 301 and status ~= 302 and status ~= 303 and status ~= 307 and status ~= 308) then
                return response
            end
            assert(redirects < 10, "too many redirects")
            if (status == 303 and method ~= "HEAD") or ((status == 301 or status == 302) and method == "POST") then
                method, body, discarded_body = "GET", nil, true
            end
            target = location
        end
    end

    function client:get(target, options) return self:request("GET", target, options) end
    function client:post(target, options) return self:request("POST", target, options) end
    return client
end

return M
