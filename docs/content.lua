local M = {}

M.pages = {
    {
        slug = "",
        path = "/",
        group = "Start",
        nav_title = "Overview",
        title = "Twig documentation",
        summary = "Twig is a Zig HTTP server that runs sites written in Lua with LSX templates, static file serving, and bundled Datastar support.",
        sections = {
            {
                id = "overview",
                title = "What Twig provides",
                blocks = {
                    {
                        kind = "p",
                        text = "A Twig site is a directory containing a `main.lua` file. Twig runs `main.lua` once before listening and again when it adds a Lua 5.5 state to handle concurrent requests.",
                    },
                    {
                        kind = "list",
                        items = {
                            "Trie-based URL routing with literal segments, `:param` captures, `*wildcard` paths, and `HEAD` fallback.",
                            "Typed request tables with decoded query parameters, URL-encoded form fields, headers, and raw bodies.",
                            "JSON encoding, decoding, and HTTP responses through `twig.json`.",
                            "LSX templates with HTML5 void elements, inline and file-based custom components (`require` / `twig.component`), `twig.embed`, and automatic escaping.",
                            "Automatic static serving from `static/` at `/`, custom mounts via `twig.static`, plus preloaded `etlua` if you prefer ERB-style templates.",
                            "Bundled Datastar v1.0.5 client delivery, signal decoding, and Server-Sent Events streaming.",
                            "Automatic hot reload on file changes, plus live browser reload and Rust-style diagnostics (`--debug`) during development.",
                        },
                    },
                },
            },
            {
                id = "minimal-example",
                title = "Minimal site",
                blocks = {
                    {
                        kind = "p",
                        text = "Save these two files in a site directory, then run Twig with that directory's path.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "main.lua",
                        code = [[local twig = require("twig")

twig.static("/assets", "static")

twig.get("/", function()
    return twig.render("templates/index.lsx", {
        title = "Notes",
        items = { "Routing", "LSX templates", "Static files" },
    })
end)

twig.get("/items/:slug", function(request)
    return {
        status = 200,
        body = "Requested " .. request.params.slug,
        headers = { ["Content-Type"] = "text/plain; charset=utf-8" },
    }
end)]],
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/index.lsx",
                        code = [[local props = ...
local items = {}
for _, item in ipairs(props.items) do
    items[#items + 1] = <li>{item}</li>
end

return <><!DOCTYPE html>
<html lang="en">
    <head><title>{props.title}</title></head>
    <body>
        <h1>{props.title}</h1>
        <ul>{items}</ul>
    </body>
</html>
</>]],
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[zig build run -- path/to/site
# In another terminal
curl -i http://127.0.0.1:8000/
curl -i http://127.0.0.1:8000/items/first]],
                    },
                },
            },
            {
                id = "guides",
                title = "Documentation map",
                blocks = {
                    {
                        kind = "links",
                        items = {
                            {
                                title = "Getting started",
                                href = "/getting-started",
                                desc = "Build the binary, create a site directory, and run the included examples.",
                            },
                            {
                                title = "CLI and configuration",
                                href = "/configuration",
                                desc = "Command-line flags, `config.lua` fields, hot reload, debug mode, and the worker model.",
                            },
                            {
                                title = "Routing",
                                href = "/routing",
                                desc = "HTTP methods, path parameters, wildcards, route precedence, and status codes.",
                            },
                            {
                                title = "Requests and responses",
                                href = "/requests-and-responses",
                                desc = "Request table fields, body limits, response tables, headers, and Content-Type detection.",
                            },
                            {
                                title = "JSON",
                                href = "/json",
                                desc = "Send JSON responses, validate request bodies, and round-trip Lua values.",
                            },
                            {
                                title = "LSX templates",
                                href = "/templates",
                                desc = "Template syntax, props, fragments, components, escaping rules, `twig.raw`, and `etlua`.",
                            },
                            {
                                title = "Static files",
                                href = "/static-files",
                                desc = "Serving directories with `twig.static`, path validation, and conditional requests.",
                            },
                            {
                                title = "Datastar and streaming",
                                href = "/datastar",
                                desc = "Serving the bundled Datastar client, reading signals, and streaming SSE element patches.",
                            },
                            {
                                title = "Databases",
                                href = "/databases",
                                desc = "Embedded SQLite3 and PostgreSQL connections, parameterized queries, and transactions via `twig.db`.",
                            },
                            {
                                title = "Editor setup and deployment",
                                href = "/editor-and-deployment",
                                desc = "Configuring LuaLS type definitions and running a site under systemd.",
                            },
                            {
                                title = "API reference",
                                href = "/api",
                                desc = "Signatures and behavior for every function and field on `twig`.",
                            },
                        },
                    },
                },
            },
        },
    },

    {
        slug = "getting-started",
        path = "/getting-started",
        group = "Start",
        title = "Getting started",
        summary = "Build the Twig server, create your first site, and inspect the bundled examples.",
        sections = {
            {
                id = "prerequisites",
                title = "Prerequisites and building",
                blocks = {
                    {
                        kind = "p",
                        text = "Twig builds with Zig 0.17.1 and expects `zlua` checked out alongside the repository at `../zlua`. If you use Nix, the repository flake provides Zig, ZLS, and LuaLS.",
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[nix develop
zig build
zig build test]],
                    },
                    {
                        kind = "p",
                        text = "Building installs the server executable at `zig-out/bin/twig`. You can run it directly or through `zig build run --`.",
                    },
                },
            },
            {
                id = "site-layout",
                title = "Site directory layout",
                blocks = {
                    {
                        kind = "p",
                        text = "Pass a site directory as the positional argument to the server. If omitted, the server uses the current working directory.",
                    },
                    {
                        kind = "code",
                        lang = "text",
                        code = [[my-site/
  config.lua        -- Optional address, port, and max_streams
  main.lua          -- Required entry point that registers routes
  templates/        -- LSX templates & components (twig.render / require)
    index.lsx
  static/           -- Static files routed automatically at /
    style.css]],
                    },
                },
            },
            {
                id = "first-site",
                title = "Create a site",
                blocks = {
                    {
                        kind = "p",
                        text = "Scaffold a new site directory with `twig init`. Existing files are never overwritten.",
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[twig init my-site
twig --debug my-site]],
                    },
                    {
                        kind = "p",
                        text = "Or create `config.lua`, `main.lua`, and an LSX template manually:",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "config.lua",
                        code = [[return {
    address = "127.0.0.1",
    port = 8000,
}]],
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "main.lua",
                        code = [[local twig = require("twig")

twig.get("/", function()
    return twig.render("templates/home.lsx", { name = "world" })
end, "home")

twig.get("/hello/:name", function(request)
    return twig.render("templates/home.lsx", { name = request.params.name })
end, "hello")]],
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/home.lsx",
                        code = [[local twig = require("twig")
local props = ...

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Hello</title>
    <link rel="stylesheet" href="/style.css">
</head>
<body>
    <h1>Hello, { props.name }</h1>
    <p><a href={ twig.url_for("hello", { name = "Twig" }) }>Say hello</a></p>
</body>
</html>
</>]],
                    },
                    {
                        kind = "p",
                        text = "Start the server with `--debug` so template and route edits reload automatically and Lua errors display in the browser.",
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[zig build run -- --debug my-site]],
                    },
                },
            },
            {
                id = "examples",
                title = "Included examples",
                blocks = {
                    {
                        kind = "p",
                        text = "The `examples/` directory contains runnable sites demonstrating routing, forms, LSX templates, `etlua`, and Datastar streams.",
                    },
                    {
                        kind = "table",
                        headers = { "Directory", "Default address", "Demonstrates" },
                        rows = {
                            { "`examples/simple`", "`http://0.0.0.0:6969`", "Basic route, LSX template, and static assets" },
                            { "`examples/field-journal`", "`http://127.0.0.1:6970`", "Article index, dispatch pages, and local images" },
                            { "`examples/common-kiln`", "`http://127.0.0.1:6971`", "Filtered schedule, POST form validation (`422`), and `303` redirect" },
                            { "`examples/interline`", "`http://127.0.0.1:6972`", "Datastar signals, fragment updates, and SSE streaming" },
                            { "`examples/flask_routing`", "`http://127.0.0.1:6973`", "URL parameters, GET/POST on one path, and Lua error tracebacks" },
                            { "`examples/flask_templates`", "`http://127.0.0.1:6974`", "LSX templates, static CSS, and missing-template errors" },
                            { "`examples/json-api`", "`http://127.0.0.1:6976`", "JSON responses, request decoding, and field validation" },
                            { "`examples/relay`", "`http://127.0.0.1:6977`", "Datastar incident desk backed by SQLite, live search, and streamed drills" },
                            { "`examples/drive`", "`http://127.0.0.1:6978`", "Cloud file manager with folders, multipart uploads, downloads, previews, and trash" },
                            { "`examples/etlua_templating`", "`http://127.0.0.1:8000`", "Rendering with the preloaded `etlua` module" },
                        },
                    },
                },
            },
        },
    },

    {
        slug = "configuration",
        path = "/configuration",
        group = "Start",
        title = "CLI and configuration",
        summary = "Command-line options, config.lua settings, hot reload, debug error pages, and the worker model.",
        sections = {
            {
                id = "cli",
                title = "Command-line usage",
                blocks = {
                    {
                        kind = "code",
                        lang = "sh",
                        code = [=[twig [serve] [--debug | -/debug] [site-directory]
twig init [dir]
twig test [site-directory]
twig types
twig lsp
twig version
twig help]=],
                    },
                    {
                        kind = "table",
                        headers = { "Command / Flag", "Behavior" },
                        rows = {
                            { "`serve [dir]`", "Starts the server for `dir` (default command when omitted; `dir` defaults to `.`)." },
                            { "`init [dir]`", "Scaffolds a starter site (`main.lua`, `config.lua`, `templates/`, `static/`) and syncs cached LuaLS types to `~/.cache/twig/lsp-types`." },
                            { "`test [dir]`", "Runs the site's `test.lua` with an in-memory HTTP client and exits." },
                            { "`types`", "Prints the embedded `twig.d.lua` LuaLS type definitions to stdout and exits." },
                            { "`lsp`", "Starts the built-in LSX language server over stdio (diagnostics, completions, hover, and LuaLS forwarding)." },
                            { "`version`", "Prints the version string and exits." },
                            { "`help`", "Prints usage text and exits." },
                            { "`--debug`, `-/debug`", "Enables (`--debug`) or disables (`-/debug`) live browser reload, request duration logs, startup route listing, `twig.log.debug`, and browser HTTP 500 diagnostics." },
                            { "`--`", "Stops command and flag parsing so a site directory starting with `-` or matching a subcommand name can be passed." },
                        },
                    },
                },
            },
            {
                id = "config-lua",
                title = "config.lua",
                blocks = {
                    {
                        kind = "p",
                        text = "An optional `config.lua` file in the site root can return a table to override default server settings. If `config.lua` is missing, unreadable, or does not return a table, defaults are used.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "config.lua",
                        code = [[return {
    address = "127.0.0.1",
    port = 8000,
    max_streams = 8,
}]],
                    },
                    {
                        kind = "table",
                        headers = { "Field", "Type", "Default", "Notes" },
                        rows = {
                            { "`address`", "`string`", "`\"127.0.0.1\"`", "IPv4 bind address parsed as an IPv4 literal." },
                            { "`port`", "`integer` or `string`", "`8000`", "TCP port in `0`–`65535`. String values are parsed with base auto-detection." },
                            { "`max_streams`", "`integer`", "`n_workers / 4`", "Nonnegative integer limiting concurrent Datastar streams. Clamped to at most `n_workers - 1`." },
                        },
                    },
                    {
                        kind = "note",
                        text = "Changes to `config.lua` are read only at startup. Restart the server after editing bind address, port, or `max_streams`.",
                    },
                },
            },
            {
                id = "hot-reload-and-debug",
                title = "Hot reload and debug mode",
                blocks = {
                    {
                        kind = "p",
                        text = "A background task always snapshots file metadata (inode, kind, size, mtime, ctime) across the site directory every 250 ms, including subdirectories. It skips hidden files and directories (names starting with `.`) and SQLite database/WAL/SHM/journal files, and does not follow symlinks.",
                    },
                    {
                        kind = "p",
                        text = "When any watched file is edited, added, atomically replaced, or deleted, Twig increments a site revision counter. Each worker checks that revision before dispatching a request and rebuilds its Lua state from `main.lua`. If reloading fails, the worker logs a warning and keeps serving its previous working state.",
                    },
                    {
                        kind = "p",
                        text = "With `--debug`, Twig prints registered routes at startup, logs each HTTP request with its duration, injects a live-reload script on `GET` HTML responses via `/_twig/reload`, and serves an HTTP 500 diagnostic page (`Cache-Control: no-store`) for handler failures, LSX syntax errors, and `main.lua` reload errors. Saving a fix reloads open tabs automatically.",
                    },
                    {
                        kind = "code",
                        lang = "text",
                        label = "LSX syntax error output",
                        code = [[error: mismatched closing tag `</h2>`, expected `</h1>`
 --> templates/index.lsx:2:21
  |
2 | return <div><h1>oops</h2></div>
  |                     ^^^^^ expected `</h1>`
  |
note: opening `<h1>` starts here
 --> templates/index.lsx:2:13
  |
2 | return <div><h1>oops</h2></div>
  |             ^^^]],
                    },
                },
            },
            {
                id = "worker-model",
                title = "Worker pool and Lua state",
                blocks = {
                    {
                        kind = "p",
                        text = "Twig compiles `main.lua` and executes it in one Lua 5.5 state (running generational GC) before listening. The LIFO worker pool grows up to `4 * cpu_count` states when concurrent requests need them. Static routes match against a read-only route snapshot without leasing a Lua state, and request fields (`headers`, `query`, `form`, `params`) are materialized lazily when a handler reads them.",
                    },
                    {
                        kind = "note",
                        title = "Per-state data",
                        text = "Lua tables and module-level variables belong to their Lua state and reset on file-change reloads. Use shared storage for data that concurrent requests must see.",
                    },
                    {
                        kind = "p",
                        text = "Twig admits up to 4,096 connections at a time. At capacity, new connections wait in the operating system's listen backlog. On Unix, readable sockets wait in the poller until a worker has room.",
                    },
                    {
                        kind = "p",
                        text = "Unix parks idle keep-alive connections for up to five seconds. Windows uses a one-second keep-alive idle timeout. On Unix, `SIGINT` or `SIGTERM` stops accepting connections and gives in-flight requests up to ten seconds to finish.",
                    },
                },
            },
        },
    },

    {
        slug = "routing",
        path = "/routing",
        group = "Core",
        title = "Routing",
        summary = "Register handlers for HTTP methods, named parameters, and wildcard paths.",
        sections = {
            {
                id = "registering-routes",
                title = "Registering routes",
                blocks = {
                    {
                        kind = "p",
                        text = "Register routes in `main.lua` using `twig.get`, `twig.post`, or `twig.route` for any supported HTTP method.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[local twig = require("twig")

twig.get("/", function(request)
    return "<!doctype html><h1>Home</h1>"
end)

twig.post("/submit", function(request)
    return twig.redirect("/", 303)
end)

twig.route("/items/:id", "DELETE", function(request)
    return { status = 204 }
end)]],
                    },
                    {
                        kind = "p",
                        text = "Supported HTTP method names are `GET`, `HEAD`, `POST`, `PUT`, `DELETE`, `CONNECT`, `OPTIONS`, `TRACE`, `PATCH`, and `QUERY`. Registering the same path shape and method a second time replaces the earlier handler.",
                    },
                },
            },
            {
                id = "named-routes",
                title = "Named routes and URL generation",
                blocks = {
                    {
                        kind = "p",
                        text = "Pass a unique, non-empty name as the last argument to `twig.get`, `twig.post`, or `twig.route`. Use that name with `twig.url_for` in a route handler or LSX template. Replacing a route also replaces its name.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[twig.get("/articles/:slug", show_article, "article")

local url = twig.url_for("article", { slug = "first post" }, { preview = true })
-- /articles/first%20post?preview=true

return twig.redirect(url, 303)]],
                    },
                    {
                        kind = "p",
                        text = "Pass unencoded strings or numbers for path parameters. Twig encodes slashes in single-segment parameters and preserves slashes between non-empty wildcard segments. Query fields accept strings, numbers, and booleans. Use `nil` for the parameter table if you only need query fields. An unknown route name or a missing, invalid, or extra path parameter raises a Lua error.",
                    },
                },
            },
            {
                id = "path-patterns",
                title = "Path patterns and captures",
                blocks = {
                    {
                        kind = "p",
                        text = "Every route path must start with `/`. Path segments can be literals, single-segment parameters, or a trailing wildcard.",
                    },
                    {
                        kind = "table",
                        headers = { "Pattern", "Example URL", "Captured `request.params`" },
                        rows = {
                            { "`/posts/latest`", "`/posts/latest`", "`{}`" },
                            { "`/users/:id`", "`/users/ada`", "`{ id = \"ada\" }`" },
                            { "`/files/*path`", "`/files/img/logo.svg`", "`{ path = \"img/logo.svg\" }`" },
                        },
                    },
                    {
                        kind = "list",
                        items = {
                            "`:param` must include a name after `:` and matches one non-empty path segment.",
                            "`*wildcard` must include a name after `*` and must be the final segment of the route. Trailing and repeated slashes in wildcard captures are normalized.",
                            "Route captures retain their original URL encoding; decode percent-escapes yourself if you need decoded values.",
                            "Because parameter names belong to each registered route, `/items/:name` on `GET` and `/items/:slug` on `POST` can coexist without overwriting each other's capture name.",
                        },
                    },
                },
            },
            {
                id = "precedence",
                title = "Precedence and method matching",
                blocks = {
                    {
                        kind = "p",
                        text = "At each path segment, the router checks children in fixed order:",
                    },
                    {
                        kind = "list",
                        items = {
                            "Literal segment match (highest priority).",
                            "Named parameter `:param`.",
                            "Trailing wildcard `*wildcard` (lowest priority).",
                        },
                    },
                    {
                        kind = "p",
                        text = "Once the most specific matching path node is selected, Twig checks the request method on that node. An explicit `HEAD` route takes precedence over `GET`; if no `HEAD` route is registered, `HEAD` falls back to the `GET` handler with `request.method == \"HEAD\"`.",
                    },
                    {
                        kind = "p",
                        text = "If a path matches another method but not the requested one, Twig returns `405 Method Not Allowed` with an `Allow` header listing the permitted methods (including `HEAD` whenever `GET` is registered). Unmatched paths return `404 Not Found`.",
                    },
                },
            },
        },
    },

    {
        slug = "requests-and-responses",
        path = "/requests-and-responses",
        group = "Core",
        title = "Requests and responses",
        summary = "Inspect incoming HTTP request fields and return strings, response tables, or streams.",
        sections = {
            {
                id = "request-table",
                title = "The request table",
                blocks = {
                    {
                        kind = "p",
                        text = "Every route handler receives a single `request` table describing the incoming HTTP request.",
                    },
                    {
                        kind = "table",
                        headers = { "Field", "Type", "Description" },
                        rows = {
                            { "`request.method`", "`string`", "Incoming HTTP method, including `\"HEAD\"` when falling back to a `GET` route." },
                            { "`request.path`", "`string`", "URL path without the query string." },
                            { "`request.params`", "`table<string, string>`", "Named route captures. Values retain URL encoding." },
                            { "`request.query`", "`table<string, string>`", "Decoded query string fields (`+` becomes space, `%XX` decoded). Last value wins on duplicate keys." },
                            { "`request.headers`", "`table<string, string>`", "Request headers keyed by lowercase header name. Last value wins on duplicate headers." },
                            { "`request.body`", "`string`", "Raw request body, or `\"\"` when no body is sent." },
                            { "`request.form`", "`table<string, string>`", "Decoded form fields when `Content-Type` is `application/x-www-form-urlencoded`; empty table otherwise." },
                            { "`request.signals`", "`table` or `nil`", "Decoded Datastar signal table on Datastar requests; `nil` otherwise." },
                        },
                    },
                    {
                        kind = "p",
                        text = "Malformed percent-encoding in query or form fields returns `400 Bad Request`. Bare query keys such as `?draft` decode to an empty string (`request.query.draft == \"\"`).",
                    },
                },
            },
            {
                id = "body-limits",
                title = "Request body limits",
                blocks = {
                    {
                        kind = "p",
                        text = "Twig reads up to 1 MiB of request body, including chunked transfer-encoded bodies, with a 10-second timeout.",
                    },
                    {
                        kind = "table",
                        headers = { "Condition", "HTTP status" },
                        rows = {
                            { "Body exceeds 1 MiB (`Content-Length` or streamed)", "`413 Payload Too Large`" },
                            { "Body read exceeds 10 seconds", "`408 Request Timeout`" },
                            { "`Expect` header other than `100-continue`", "`417 Expectation Failed`" },
                            { "`HEAD` request sent with a body, or invalid body read", "`400 Bad Request`" },
                        },
                    },
                },
            },
            {
                id = "response-values",
                title = "Returning responses",
                blocks = {
                    {
                        kind = "p",
                        text = "A handler can return a `string`, a `number`, a response table, or a Datastar stream callback created with `twig.datastar.stream`.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[twig.post("/contact", function(request)
    local email = (request.form.email or ""):match("^%s*(.-)%s*$")
    if email == "" then
        return {
            status = 422,
            body = "An email address is required.",
            headers = {
                ["Content-Type"] = "text/plain; charset=utf-8",
            },
        }
    end

    return {
        status = 303,
        headers = {
            Location = "/contact?submitted=1",
            ["Set-Cookie"] = {
                "submitted=1; Path=/; HttpOnly",
                "flash=saved; Path=/",
            },
        },
    }
end)]],
                    },
                    {
                        kind = "table",
                        headers = { "Field", "Type", "Default", "Rules" },
                        rows = {
                            { "`status`", "`integer`", "`200`", "Must be an integer in `200`–`599`. Bodies are stripped for `204`, `205`, and `304`." },
                            { "`body`", "`string` or `number`", "`\"\"`", "Sent as the response payload." },
                            { "`headers`", "`table`", "`{}`", "Maps valid HTTP header names to a `string` or an array of strings for repeated headers." },
                        },
                    },
                    {
                        kind = "note",
                        title = "Managed and disallowed headers",
                        text = "Twig rejects control characters in header values, multiple `Content-Type` headers, and transport headers managed by the server (`connection`, `content-length`, `transfer-encoding`, `trailer`, `upgrade`, `keep-alive`). Returning an invalid response table results in HTTP 500.",
                    },
                },
            },
            {
                id = "redirects-and-errors",
                title = "Redirects and custom error pages",
                blocks = {
                    {
                        kind = "p",
                        text = "Return `twig.redirect(location, status?)` to send a `Location` header. The default is `302`. Use `303` after a successful form POST to send the browser to a GET page. The helper also accepts `301`, `307`, and `308`.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[twig.error_handler(404, function(request)
    return twig.render("templates/404.lsx", { path = request.path })
end)

twig.error_handler(500, function()
    return twig.render("templates/500.lsx")
end)]],
                    },
                    {
                        kind = "p",
                        text = "Twig invokes the 404 handler for unmatched routes and missing static files. It invokes the 500 handler for errors such as a failed route callback or an invalid handler response. The callback receives the request and can return a body or a response table using the registered status. Twig falls back to its built-in error response if the callback fails. With `--debug`, Twig shows the traceback for handler failures. Explicit responses from routes are sent directly.",
                    },
                },
            },
            {
                id = "testing",
                title = "Testing a site without listening",
                blocks = {
                    {
                        kind = "p",
                        text = "Save a `test.lua` alongside `main.lua` and run `twig test path/to/site`. The test script gets a client as its first argument. Requests go through Twig's normal HTTP handling in a single app worker and a failing Lua assertion makes the command exit with an error.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "test.lua",
                        code = [[---@type Twig.TestClient
local client = ...

local sent = client:post("/contact", { form = { email = "ada@example.com" } })
assert(sent.status == 303)
assert(sent.headers.location == "/contact?submitted=1")

local page = client:get(sent.headers.location)
assert(page.status == 200)]],
                    },
                    {
                        kind = "p",
                        text = "Use `client:get(path, options?)`, `client:post(path, options?)`, or `client:request(method, path, options?)`. Options include `headers`, a raw `body` or URL-encoded `form` fields, and `follow_redirects`. Redirect following accepts paths beginning with a single slash. The response has a numeric `status`, a string `body`, and lowercase `headers` with arrays for repeated values. Set up separate test data if the site writes to a database or files.",
                    },
                },
            },
            {
                id = "content-type",
                title = "Automatic Content-Type detection",
                blocks = {
                    {
                        kind = "p",
                        text = "If a handler does not set `Content-Type` and the response has a non-empty body or status `200`, Twig infers `Content-Type` first from the request path extension, then from the opening bytes of the body:",
                    },
                    {
                        kind = "table",
                        headers = { "Match", "Detected Content-Type" },
                        rows = {
                            { "`.html`", "`text/html`" },
                            { "`.css`", "`text/css`" },
                            { "`.js`", "`text/javascript`" },
                            { "`.svg`", "`image/svg+xml`" },
                            { "`.jpg`, `.jpeg`", "`image/jpeg`" },
                            { "`.xml`", "`text/xml`" },
                            { "`.lsx`", "`text/lsx`" },
                            { "Body starts with `<!doctype html`, `<!DOCTYPE html`, or `<html`", "`text/html; charset=utf-8`" },
                            { "Body starts with `<svg`", "`image/svg+xml`" },
                            { "Anything else", "`application/octet-stream`" },
                        },
                    },
                    {
                        kind = "p",
                        text = "Set `Content-Type` explicitly for HTML fragments without a `<!DOCTYPE html>` prefix and for plain text. Return `twig.json(value, status)` for an `application/json` response.",
                    },
                },
            },
        },
    },

    {
        slug = "json",
        path = "/json",
        group = "Core",
        title = "JSON",
        summary = "Return JSON responses, decode request bodies, and round-trip arrays and explicit nulls.",
        sections = {
            {
                id = "responses",
                title = "Return a JSON response",
                blocks = {
                    {
                        kind = "p",
                        text = "Return `twig.json(value, status)` from a route. It creates a response table with `Content-Type: application/json` and a default status of `200`. You can add headers to that table before returning it.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "main.lua",
                        code = [[local twig = require("twig")

twig.get("/items/:id", function(request)
    local reply = twig.json({
        id = request.params.id,
        tags = twig.json.array(),
        note = twig.json.null,
    })
    reply.headers["Cache-Control"] = "no-store"
    return reply
end)]],
                    },
                    {
                        kind = "code",
                        lang = "json",
                        label = "GET /items/ada",
                        code = [[{"id":"ada","tags":[],"note":null}]],
                    },
                },
            },
            {
                id = "requests",
                title = "Decode and validate a request",
                blocks = {
                    {
                        kind = "p",
                        text = "Decode `request.body` with `twig.json.decode`. It returns the decoded value on success or `nil, message` for invalid input. Check the message to distinguish a parse failure from a valid JSON `false`. A successful JSON `null` returns the null sentinel.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "examples/json-api/main.lua (excerpt)",
                        code = [[local twig = require("twig")

twig.post("/items/preview", function(request)
    local content_type = request.headers["content-type"] or ""
    if content_type:lower():match("^%s*([^;%s]+)") ~= "application/json" then
        return twig.json({ error = "Expected application/json" }, 415)
    end

    local item, err = twig.json.decode(request.body)
    if err then
        return twig.json({ error = "Malformed JSON" }, 400)
    end
    if type(item) ~= "table" or type(item.name) ~= "string" or not item.name:find("%S") then
        return twig.json({ error = "Name is required" }, 422)
    end

    return twig.json({ name = item.name })
end)]],
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        label = "Run the demo in one terminal",
                        code = [[zig build run -- examples/json-api]],
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        label = "Try successful and invalid requests",
                        code = [[curl -i http://127.0.0.1:6976/items/ada

curl -i http://127.0.0.1:6976/items/preview \
  -H 'Content-Type: application/json' -d '{"name":"Ada"}'

curl -i http://127.0.0.1:6976/items/preview \
  -H 'Content-Type: application/json' -d '{}'

curl -i http://127.0.0.1:6976/items/preview \
  -H 'Content-Type: application/json' -d '{"name":']],
                    },
                },
            },
            {
                id = "values",
                title = "Encode and round-trip Lua values",
                blocks = {
                    {
                        kind = "p",
                        text = "`twig.json.encode(value)` returns a JSON string. Tables with string keys encode as objects, dense integer keys starting at 1 encode as arrays, and plain empty tables encode as objects. Decoded arrays preserve their array identity when re-encoded, including empty arrays.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [=[local json = require("twig").json

assert(json.encode({}) == "{}")
assert(json.encode(json.array()) == "[]")
assert(json.encode({ "one", json.null }) == '["one",null]')

local values = assert(json.decode('{"tags":[],"note":null}'))
assert(values.note == json.null)
assert(values.missing == nil)
assert(json.encode(values.tags) == "[]")]=],
                    },
                    {
                        kind = "p",
                        text = "Encoding raises a Lua error for sparse arrays, mixed keys, table cycles, unsupported values, invalid UTF-8, and non-finite numbers. Encoding and decoding accept at most 32 value levels. When a JSON object repeats a key, decoding keeps the last value.",
                    },
                },
            },
        },
    },

    {
        slug = "templates",
        path = "/templates",
        group = "Core",
        title = "LSX templates",
        summary = "Write HTML trees directly inside Lua templates with automatic escaping, components, and fragments.",
        sections = {
            {
                id = "rendering",
                title = "Rendering a template",
                blocks = {
                    {
                        kind = "p",
                        text = "Call `twig.render(path, props)` with a path relative to the site directory. Twig reads the `.lsx` file (up to 4 MiB), folds static HTML subtrees at transpile time, caches the compiled Lua function per worker state (up to 256 templates), executes it with `props` as its first vararg (`...`), and renders the returned node tree to an HTML string in Zig. Runtime Lua errors preserve the original `.lsx` line numbers.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "main.lua",
                        code = [[twig.get("/posts", function()
    return twig.render("templates/posts.lsx", {
        title = "Posts",
        posts = {
            { slug = "first", title = "First note" },
            { slug = "second", title = "Second note" },
        },
    })
end)]],
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/posts.lsx",
                        code = [[local props = ...

local items = {}
for _, post in ipairs(props.posts) do
    items[#items + 1] = <li>
        <a href={ "/posts/" .. post.slug }>{ post.title }</a>
    </li>
end

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8" />
    <title>{ props.title }</title>
</head>
<body>
    <h1>{ props.title }</h1>
    <ul>{ items }</ul>
</body>
</html>
</>]],
                    },
                },
            },
            {
                id = "syntax",
                title = "Expressions, fragments, and attributes",
                blocks = {
                    {
                        kind = "list",
                        items = {
                            "Fragments `<>...</>` return multiple sibling nodes without adding a wrapper element. Wrap `<!DOCTYPE html>` and `<html>` in a fragment for full documents.",
                            "Braces `{ expr }` evaluate a Lua expression as a child node. Plain arrays of nodes render in order; `nil` and booleans (`true`, `false`) render nothing, allowing patterns like `is_admin and <a href=\"/admin\">Admin</a>`.",
                            "Quoted attributes (`class=\"nav\"`) preserve entities as authored. Dynamic attributes (`href={ url }`) escape string values.",
                            "Boolean attributes work both bare (`<button disabled>`) and dynamically (`aria-current={ active and \"page\" or false }`). Setting an attribute to `true` emits the attribute name alone; `false` or `nil` omits it.",
                            "The `class` attribute also accepts an array of strings, joined with spaces: `class={ { \"tab\", \"active\" } }`.",
                            "Dashed and namespaced attribute names such as `aria-label` and `data-on:click` are supported.",
                            "HTML comments (`<!-- ... -->`) are stripped from the rendered output. Standard HTML void elements (`meta`, `link`, `img`, `input`, `br`, `hr`, etc.) do not require a self-closing `/>` and omit closing tags in rendered output.",
                        },
                    },
                },
            },
            {
                id = "components",
                title = "Custom components",
                blocks = {
                    {
                        kind = "p",
                        text = "Any tag starting with an uppercase letter calls a Lua function in scope with `(props, children)`. Because the function returns an LSX node rather than a rendered string, no `twig.raw` wrapper is needed.",
                    },
                    {
                        kind = "p",
                        text = "You can define a component inline in the same template:",
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "Inline component",
                        code = [[local function Notice(props, children)
    local heading = props.title and <strong>{ props.title }</strong>
    return <aside class="notice">
        { heading }
        <div>{ children }</div>
    </aside>
end

return <Notice title="Warning">
    <p>Restart the server after editing config.lua.</p>
</Notice>]],
                    },
                    {
                        kind = "p",
                        text = "Or place reusable components in their own `.lsx` files and import them with `require(\"Layout\")` (which automatically checks `Layout.lsx` and `templates/Layout.lsx`), `require(\"templates.Layout\")`, or `twig.component(\"templates/Layout.lsx\")`:",
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/Layout.lsx",
                        code = [[local props, children = ...

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>{ props.title or "My Site" }</title>
    <link rel="stylesheet" href="/style.css">
</head>
<body>
    <main>{ children }</main>
</body>
</html>
</>]],
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/Card.lsx",
                        code = [[local props, children = ...

return <section class="card">
    <h2>{ props.title }</h2>
    { children }
</section>]],
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/index.lsx",
                        code = [[local Layout = require("Layout")
local Card = require("Card")

return <Layout title="Chess Lessons">
    <Card title="Structured Study">
        <p>Build intuition one endgame at a time.</p>
    </Card>
</Layout>]],
                    },
                },
            },
            {
                id = "embed",
                title = "Inlining files with twig.embed",
                blocks = {
                    {
                        kind = "p",
                        text = "Use `twig.embed(path)` to inline a local CSS, JavaScript, SVG, or HTML file directly into LSX. It returns a cached `Twig.RawHtml` value, so it works directly inside `<style>`, `<script>`, and HTML elements without needing `twig.raw`.",
                    },
                    {
                        kind = "p",
                        text = "Paths resolve relative to the calling file's directory first (supporting `./` and `../` within the site root), with a fallback to the site root for bare paths. Prefix with `/` to resolve explicitly from the site root. Embedded files are cached per worker state and automatically hot-reload whenever you save changes.",
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        label = "templates/Layout.lsx",
                        code = [[local twig = require("twig")
local props, children = ...

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <title>{ props.title }</title>
    -- Reads templates/fonts.css next to this file
    <style>{ twig.embed("fonts.css") }</style>
    -- Reads static/theme.js from the site root
    <script>{ twig.embed("/static/theme.js") }</script>
</head>
<body>
    <header>
        -- Reads static/icons/logo.svg via relative parent path
        <span class="logo">{ twig.embed("../static/icons/logo.svg") }</span>
    </header>
    <main>{ children }</main>
</body>
</html>
</>]],
                    },
                },
            },
            {
                id = "escaping",
                title = "Escaping and twig.raw",
                blocks = {
                    {
                        kind = "p",
                        text = "LSX escapes `&`, `<`, `>`, `\"`, and `'` in all interpolated child text and dynamic attributes. To insert trusted HTML without escaping — such as the string returned by a nested `twig.render` call or `twig.datastar.script()` — wrap it with `twig.raw(html)`.",
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        code = [[local twig = require("twig")
local props = ...
local body_html = twig.render("templates/article.lsx", props)

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8" />
    { twig.raw(twig.datastar.script()) }
</head>
<body>
    <main>{ twig.raw(body_html) }</main>
</body>
</html>
</>]],
                    },
                    {
                        kind = "note",
                        title = "Script, style, and URL safety",
                        text = "Interpolating a plain value inside `<script>` or `<style>` raises a Lua error unless wrapped in `twig.raw`. Always validate untrusted values before placing them in `href`, `src`, or event handler attributes.",
                    },
                },
            },
            {
                id = "transpiler-notes",
                title = "LSX Lua subset and diagnostics",
                blocks = {
                    {
                        kind = "p",
                        text = "The LSX transpiler parses standard Lua blocks (`if`, `for`, `while`, `local`, `function`, `break`, `return`, assignments, calls, and nested tags inside `{ ... }` expressions). A few Lua constructs are not handled by the LSX transpiler: `do ... end`, `repeat ... until`, `goto` / `::label::`, and extended long strings `[=[...]=]`. Keep complex logic in `.lua` modules and pass prepared data in `props`.",
                    },
                    {
                        kind = "p",
                        text = "Syntax errors report the exact file, line, column, offending span, and (for mismatched or unclosed tags) the opening tag location in both server logs, the `--debug` error page, and `twig lsp`.",
                    },
                },
            },
            {
                id = "etlua",
                title = "Using etlua",
                blocks = {
                    {
                        kind = "p",
                        text = "Twig preloads `etlua` in every worker state for ERB-style templates if you prefer string templates over LSX.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [=[local twig = require("twig")
local etlua = require("etlua")

local tpl = etlua.compile([[
<!doctype html>
<h1>Hello <%= name %></h1>
<ul>
<% for _, item in ipairs(items) do %>
    <li><%= item %></li>
<% end %>
</ul>
]])

twig.get("/", function()
    return tpl({ name = "Ada", items = { "One", "Two" } })
end)]=],
                    },
                },
            },
        },
    },

    {
        slug = "static-files",
        path = "/static-files",
        group = "Core",
        title = "Static files",
        summary = "Serve CSS, JavaScript, images, and other files from a directory inside your site.",
        sections = {
            {
                id = "serving-directories",
                title = "Mapping a static directory",
                blocks = {
                    {
                        kind = "p",
                        text = "Files and subdirectories inside `<site>/static` are routed automatically at `/` for `GET` and `HEAD` (for example, `static/style.css` is served at `/style.css` and `static/images/logo.png` at `/images/logo.png`), skipping hidden paths and symlinks. Explicit routes registered in `main.lua` override matching static paths. Call `twig.static(prefix, directory)` to mount another directory or custom URL prefix as a `GET` wildcard route at `<prefix>/*path`.",
                    },
                    {
                        kind = "code",
                        lang = "text",
                        label = "Automatic static/ routing",
                        code = [[my-site/static/
  style.css                 --> GET /style.css
  images/
    chess-board.jpg         --> GET /images/chess-board.jpg
  fonts/
    open-sans.woff2         --> GET /fonts/open-sans.woff2
  .DS_Store                 --> ignored (hidden files/folders are skipped)]],
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "Custom prefixes with twig.static",
                        code = [[local twig = require("twig")

-- Serves <site>/static/app.css at /assets/app.css (in addition to automatic /app.css)
twig.static("/assets", "static")

-- Serves <site>/public/robots.txt at /robots.txt
twig.static("/", "public")]],
                    },
                    {
                        kind = "p",
                        text = "Because literal and parameterized routes have higher precedence than wildcards, explicit routes like `twig.get(\"/\", ...)` continue to work alongside `twig.static(\"/\", \"public\")`.",
                    },
                },
            },
            {
                id = "safety-and-limits",
                title = "Path safety, caching, and MIME types",
                blocks = {
                    {
                        kind = "list",
                        items = {
                            "Path traversal segments (`.` and `..`), backslashes (`\\`), and NUL bytes are rejected with `404 Not Found`.",
                            "Missing files and directory paths return `404 Not Found` (`text/plain; charset=utf-8`).",
                            "Twig matches static routes against a read-only route snapshot without leasing a Lua worker state, streams regular files, rejects paths through symlinks inside the static directory, and sends an `ETag` with each file.",
                            "Response `Content-Type` is inferred from the file extension using Twig's extension map (`.css`, `.js`, `.html`, `.svg`, `.jpg`/`.jpeg`, `.xml`, `.lsx`) with fallback sniffing.",
                        },
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        label = "Check an asset from the simple demo",
                        code = [[url=http://127.0.0.1:6969/style.css
etag=$(curl -fsSI "$url" | awk 'tolower($1) == "etag:" { sub(/\r$/, "", $2); print $2 }')
curl -i "$url" -H "If-None-Match: $etag"]],
                    },
                },
            },
        },
    },

    {
        slug = "datastar",
        path = "/datastar",
        group = "Interactive",
        title = "Datastar and streaming",
        summary = "Load the bundled Datastar client, decode client signals, and stream SSE element patches.",
        sections = {
            {
                id = "relay-example",
                title = "Try the Relay incident desk",
                blocks = {
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[zig build run -- examples/relay]],
                    },
                    {
                        kind = "p",
                        text = "Open http://127.0.0.1:6977. Search for webhook to filter the queue as you type. Clear the search, open the checkout incident, and acknowledge or resolve it. Run the Cache degradation drill, watch the streamed steps, then open the new incident from the completion link. Stop updates cancels an active stream.",
                    },
                    {
                        kind = "list",
                        items = {
                            "`data-bind` keeps the controls and Datastar signals in sync. The search and filters send signals with `@get`, and the handler reads them with `twig.datastar.signals(request)`.",
                            "A triage action sends an `@post` request. Lua commits the status change to SQLite and returns updated LSX fragments for the queue, details, and totals in one SSE event.",
                            "The drill uses `twig.datastar.stream` to send several patches for the same progress panel. A browser-side `AbortController` lets the user stop the stream.",
                            "Ordinary HTTP requests still use full-page rendering and redirects. The SQLite file `examples/relay/relay.sqlite` stores the sample data and later changes.",
                        },
                    },
                },
            },
            {
                id = "bundled-client",
                title = "Including the bundled client",
                blocks = {
                    {
                        kind = "p",
                        text = "Twig embeds Datastar v1.0.5 directly in the server binary and serves it at `/_twig/datastar-1.0.5.js` with `Cache-Control: public, max-age=31536000, immutable`. Insert the script tag in your template `<head>` with `twig.datastar.script()`.",
                    },
                    {
                        kind = "p",
                        text = "Start Twig with `--debug` to load Twig's built-in Datastar Inspector automatically on pages that call `twig.datastar.script()`. Press `Alt+D` or click **Inspector** to inspect and edit signals, apply JSON patches, watch fetch and patch events, and highlight `data-*` elements. Placing a custom `datastar-inspector.js` beside `main.lua` overrides the built-in inspector.",
                    },
                    {
                        kind = "code",
                        lang = "lsx",
                        code = [[local twig = require("twig")

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8" />
    { twig.raw(twig.datastar.script()) }
</head>
<body data-signals="{count: 0}">
    <button type="button" data-on:click="@post('/increment')">Increment</button>
    <p id="count">0</p>
</body>
</html>
</>]],
                    },
                },
            },
            {
                id = "reading-signals",
                title = "Reading Datastar signals",
                blocks = {
                    {
                        kind = "p",
                        text = "Call `twig.datastar.signals(request)` (or read `request.signals` directly) to inspect decoded signals sent by Datastar.",
                    },
                    {
                        kind = "list",
                        items = {
                            "Ordinary requests without `Datastar-Request: true` return `nil`.",
                            "Datastar requests with no signals return an empty table `{}`.",
                            "For `GET`, `HEAD`, and `DELETE`, Twig decodes JSON from the `datastar` query parameter. For other methods, Twig reads the `application/json` request body.",
                            "JSON objects become Lua tables, JSON arrays become 1-indexed Lua arrays, and JSON `null` becomes the sentinel `twig.json_null`.",
                            "Malformed JSON, a non-object JSON root, non-finite numbers, or nesting depth of 32 or more returns `400 Bad Request` before your handler runs.",
                        },
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[twig.post("/increment", function(request)
    local signals = twig.datastar.signals(request)
    local next_count = (signals and tonumber(signals.count) or 0) + 1
    local html = string.format('<p id="count">%d</p>', next_count)

    if signals then
        return twig.datastar.stream(function(patch)
            patch(html)
        end)
    end
    return { body = html, headers = { ["Content-Type"] = "text/html; charset=utf-8" } }
end)]],
                    },
                },
            },
            {
                id = "streaming",
                title = "Streaming SSE element patches",
                blocks = {
                    {
                        kind = "p",
                        text = "Return `twig.datastar.stream(function(patch) ... end)` from a handler to open a `text/event-stream; charset=utf-8` response with `Cache-Control: no-cache, no-transform`.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[twig.get("/updates", function()
    return twig.datastar.stream(function(patch)
        patch('<p id="status">Step 1 of 3</p>')
        patch('<p id="status">Step 2 of 3</p>', 1000)
        patch('<p id="status">Done</p>', 1000)
    end)
end)]],
                    },
                    {
                        kind = "list",
                        items = {
                            "Each `patch(html)` call emits a `datastar-patch-elements` event (framing every line with `data: elements `) and flushes immediately.",
                            "The optional second argument `delay_ms` sleeps for that many milliseconds before sending the patch. Negative values raise a Lua error.",
                            "The stream ends cleanly when the callback returns. Calling `patch` after disconnect, cancellation, or callback return raises a Lua error.",
                            "Each open stream occupies one worker. By default, streams may use up to `n_workers / 4` workers (clamped to `n_workers - 1`). Adjust this with `max_streams` in `config.lua`. When capacity is reached, Twig responds with `503 Service Unavailable` and `Retry-After: 1`.",
                        },
                    },
                },
            },
        },
    },

    {
        slug = "databases",
        path = "/databases",
        group = "Interactive",
        title = "Databases",
        summary = "Query statically-linked SQLite3 databases and PostgreSQL servers with a single Lua API.",
        sections = {
            {
                id = "opening-connections",
                title = "Opening a database",
                blocks = {
                    {
                        kind = "p",
                        text = "Call `twig.db.open(dsn)` with either a SQLite path or a PostgreSQL URL. SQLite3 is statically compiled into the Twig binary (with FTS5, JSON1, foreign keys, 5-second busy timeout, and WAL mode for file-backed databases). PostgreSQL uses a built-in wire protocol v3 client supporting trust, cleartext, MD5, and SCRAM-SHA-256 authentication.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[local twig = require("twig")

-- SQLite3 (relative paths resolve from the site directory)
local db = twig.db.open("data/app.db")

-- Explicit sqlite: scheme or in-memory database
local mem = twig.db.open(":memory:")

-- PostgreSQL
local pg = twig.db.open("postgres://user:password@127.0.0.1:5432/mydb")]],
                    },
                    {
                        kind = "note",
                        title = "Connection lifecycle",
                        text = "Every `Twig.Db` handle implements `__gc` and Lua's `__close` metamethod, so connections close automatically on file-change reloads, shutdown, leaving a `<close>` block, or explicit `db:close()`.",
                    },
                },
            },
            {
                id = "where-to-open",
                title = "Where it is safe (and unsafe) to open a database",
                blocks = {
                    {
                        kind = "p",
                        text = "Each Lua state executes `main.lua` independently. Opening a database at the top level creates one connection per initialized state, up to `4 * cpu_count` connections.",
                    },
                    {
                        kind = "table",
                        headers = { "Location & driver", "Status", "Behavior and guidance" },
                        rows = {
                            { "Top-level `main.lua` with file-backed SQLite", "Safe (recommended)", "Each worker opens its own handle to the same database file with WAL mode (`synchronous = NORMAL`, `temp_store = MEMORY`), a 5-second busy timeout, and a per-connection cache of up to 128 prepared statements. SQLite database, WAL, SHM, and journal files are ignored by hot reload. Run idempotent schema setup (`CREATE TABLE IF NOT EXISTS ...`) once at top level." },
                            { "Inside a route handler with `local db <close> = twig.db.open(...)`", "Safe", "Closes deterministically when the handler returns or errors. Recommended for PostgreSQL when you want to avoid keeping up to `4 * cpu_count` persistent connections open, or to recover cleanly across database restarts." },
                            { "Top-level `main.lua` with PostgreSQL", "Use with care", "Opens up to `4 * cpu_count` persistent TCP connections (one per initialized Lua state). Ensure PostgreSQL `max_connections` (or a pooler such as PgBouncer) allows this, and note that a dropped top-level connection is not auto-reconnected." },
                            { "Top-level `main.lua` with SQLite `:memory:`", "Unsafe for shared state", "Each worker gets its own separate in-memory database. Writes on one worker are invisible to other workers, and file-change reloads wipe all `:memory:` databases. Use `:memory:` only for isolated per-request scratch queries or tests." },
                            { "Inside a route handler without `<close>` or `db:close()`", "Unsafe under load", "Leaves handles open until Lua garbage collection runs, which can exhaust file descriptors or PostgreSQL `max_connections` under concurrency." },
                            { "Inside an `.lsx` template", "Avoid", "Keep database opens and queries in `main.lua` or Lua modules and pass prepared data in `props` to `twig.render()`, so templates stay pure and DB errors fail before rendering." },
                            { "Holding a transaction across `patch(..., delay_ms)` in a Datastar stream", "Unsafe", "Sleeping inside `db:transaction()` holds a SQLite write lock (causing other workers to hit busy timeouts) or pins a PostgreSQL transaction open. Run short queries/transactions between patches instead." },
                        },
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        label = "Per-request connection with <close>",
                        code = [[twig.get("/posts/:slug", function(request)
    local db <close> = twig.db.open("postgres://user:pass@127.0.0.1:5432/blog")
    local post = db:one("SELECT id, title, body FROM posts WHERE slug = $1", request.params.slug)
    if not post then
        return { status = 404, body = "Not found" }
    end
    return twig.render("templates/post.lsx", { post = post })
end)]],
                    },
                },
            },
            {
                id = "queries-and-writes",
                title = "Queries, writes, and placeholders",
                blocks = {
                    {
                        kind = "p",
                        text = "Use `db:exec`, `db:query`, and `db:one` with either `?` or `$1` placeholders — Twig rewrites placeholders automatically for the active driver while skipping string literals, identifiers, and comments. Pass parameters either as variadic arguments or as a single array table.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [=[db:exec([[
    CREATE TABLE IF NOT EXISTS notes (
        id INTEGER PRIMARY KEY,
        slug TEXT UNIQUE NOT NULL,
        title TEXT NOT NULL,
        body TEXT
    )
]])

local res = db:exec(
    "INSERT INTO notes (slug, title, body) VALUES (?, ?, ?)",
    "welcome", "Welcome", nil
)
-- res.changes == 1, res.last_insert_id == 1 (SQLite)

local rows = db:query("SELECT id, slug, title FROM notes ORDER BY id DESC")
local note = db:one("SELECT * FROM notes WHERE slug = $1", { "welcome" })]=],
                    },
                    {
                        kind = "list",
                        items = {
                            "`db:query(sql, ...)` returns a 1-indexed array of column-keyed row tables (`{}` when empty). SQL `NULL` columns are omitted (`nil`).",
                            "`db:one(sql, ...)` returns the first matching row table, or `nil` when no row matches.",
                            "`db:exec(sql, ...)` returns `{ changes = integer, last_insert_id = integer? }`.",
                            "Use `twig.db.null` (or `twig.json_null`) to bind explicit SQL `NULL` inside a parameter table without creating Lua array holes.",
                        },
                    },
                },
            },
            {
                id = "transactions",
                title = "Transactions",
                blocks = {
                    {
                        kind = "p",
                        text = "Wrap multi-statement writes in `db:transaction(fn)`. Twig runs `BEGIN`, invokes `fn(db)`, runs `COMMIT` and returns the callback's return values on success, or runs `ROLLBACK` and re-raises the error on failure.",
                    },
                    {
                        kind = "code",
                        lang = "lua",
                        code = [[local id = db:transaction(function(tx)
    local res = tx:exec("INSERT INTO notes (slug, title) VALUES (?, ?)", "draft", "Draft")
    tx:exec("INSERT INTO audit (action) VALUES (?)", "created:" .. res.last_insert_id)
    return res.last_insert_id
end)]],
                    },
                },
            },
        },
    },

    {
        slug = "editor-and-deployment",
        path = "/editor-and-deployment",
        group = "Interactive",
        title = "Editor setup and deployment",
        summary = "Enable LuaLS completions and type checking, and run a Twig site as a systemd service.",
        sections = {
            {
                id = "luals",
                title = "LuaLS editor support",
                blocks = {
                    {
                        kind = "p",
                        text = "The repository includes type declarations in `types/twig.d.lua`. Opening the repository root with LuaLS picks up `.luarc.json` automatically so `require(\"twig\")` provides completions and request/response types.",
                    },
                    {
                        kind = "code",
                        lang = "json",
                        label = ".luarc.json",
                        code = [[{
  "runtime.version": "Lua 5.5",
  "workspace.library": ["./types"]
}]],
                    },
                    {
                        kind = "p",
                        text = "For a site stored in a separate repository, `twig lsp` and `twig init` automatically sync the embedded type definitions into `~/.cache/twig/lsp-types` (or `$XDG_CACHE_HOME/twig/lsp-types`) so you don't need to commit `types/twig.d.lua` in every repo. To export them manually:",
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[mkdir -p types
twig types > types/twig.d.lua]],
                    },
                },
            },
            {
                id = "lsx-lsp",
                title = "LSX language server",
                blocks = {
                    {
                        kind = "p",
                        text = "Run `twig lsp` as an editor language server for `.lsx` files. It reports LSX syntax diagnostics at the exact line and column, provides completions and hover docs for `twig.*` (`twig.embed`, `twig.component`, `twig.json`, `twig.db`, `twig.datastar`, `twig.log`), ~100 HTML5 tags (with MDN references on hover), Datastar attributes, and local/workspace LSX components (`<Layout>`, `</Layout>`), supports go-to-definition (`gd`) on components and `require` / `twig.component` / `twig.render` / `twig.embed` paths, and forwards Lua expressions to `lua-language-server` while filtering out synthetic whitespace hints.",
                    },
                },
            },
            {
                id = "systemd",
                title = "Running under systemd",
                blocks = {
                    {
                        kind = "p",
                        text = "On Linux, copy the compiled binary to `~/twig`, place your site in `~/site`, and create a user unit file at `~/.config/systemd/user/twig.service`.",
                    },
                    {
                        kind = "code",
                        lang = "ini",
                        label = "~/.config/systemd/user/twig.service",
                        code = [[[Unit]
Description=Twig
After=network.target

[Service]
ExecStart=%h/twig %h/site
WorkingDirectory=%h/site
Restart=on-failure

[Install]
WantedBy=default.target]],
                    },
                    {
                        kind = "p",
                        text = "Enable and start the service, then follow its logs with `journalctl`:",
                    },
                    {
                        kind = "code",
                        lang = "sh",
                        code = [[systemctl --user daemon-reload
systemctl --user enable --now twig
systemctl --user status twig
journalctl --user -u twig.service -f]],
                    },
                    {
                        kind = "p",
                        text = "Run `sudo loginctl enable-linger \"$USER\"` if the service should remain running after you log out.",
                    },
                },
            },
        },
    },

    {
        slug = "api",
        path = "/api",
        group = "Reference",
        title = "API reference",
        summary = "Complete reference for the twig Lua module, request and response tables, and configuration fields.",
        sections = {
            {
                id = "module-functions",
                title = "twig module",
                blocks = {
                    {
                        kind = "p",
                        text = "Load the module in `main.lua` or any LSX template with `local twig = require(\"twig\")`.",
                    },
                    {
                        kind = "api",
                        signature = "twig.route(path, method, handler, name?)",
                        summary = "Register a handler for a path pattern and HTTP method.",
                        details = {
                            "`path`: string starting with `/`; supports `:param` and trailing `*wildcard` segments.",
                            "`method`: `\"GET\"`, `\"HEAD\"`, `\"POST\"`, `\"PUT\"`, `\"DELETE\"`, `\"CONNECT\"`, `\"OPTIONS\"`, `\"TRACE\"`, `\"PATCH\"`, or `\"QUERY\"`.",
                            "`handler`: `fun(request: Twig.Request): string|number|Twig.Response|Twig.Stream`.",
                            "`name`: optional unique string for `twig.url_for`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.get(path, handler, name?)",
                        summary = "Shorthand for `twig.route(path, \"GET\", handler, name)`.",
                        details = {
                            "Also handles `HEAD` requests unless an explicit `HEAD` route is registered for the same path.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.post(path, handler, name?)",
                        summary = "Shorthand for `twig.route(path, \"POST\", handler, name)`.",
                        details = {},
                    },
                    {
                        kind = "api",
                        signature = "twig.url_for(name, params?, query?)",
                        summary = "Build a site-relative URL from a named route.",
                        details = { "Pass unencoded strings or numbers for path parameters and strings, numbers, or booleans for query fields." },
                    },
                    {
                        kind = "api",
                        signature = "twig.redirect(location, status?)",
                        summary = "Return a response table with a `Location` header.",
                        details = { "Defaults to `302`. Also accepts `301`, `303`, `307`, and `308`." },
                    },
                    {
                        kind = "api",
                        signature = "twig.error_handler(status, handler)",
                        summary = "Register a custom handler for server-generated `404` or `500` responses.",
                        details = { "The handler receives a `Twig.Request` and returns a body or a response table with the registered status." },
                    },
                    {
                        kind = "api",
                        signature = "twig.static(prefix, directory)",
                        summary = "Serve files from `<site>/<directory>` under `<prefix>/*path`.",
                        details = {
                            "`prefix`: URL prefix such as `\"/assets\"` or `\"/\"`.",
                            "`directory`: site-relative directory path such as `\"static\"`.",
                            "Streams regular files and returns `304 Not Modified` for a matching `If-None-Match`.",
                            "Rejects traversal components, backslashes, NUL bytes, and symlinks inside the static directory.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.render(path, props?)",
                        summary = "Compile and render a site-relative `.lsx` template to an HTML string.",
                        details = {
                            "`path`: site-relative path to an `.lsx` file (up to 4 MiB).",
                            "`props`: optional table passed as `...` into the template chunk.",
                            "Returns an HTML `string`. Wrap with `twig.raw()` when inserting into another LSX template, or import the file as a component instead.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.component(path)",
                        summary = "Load a site-relative `.lsx` file as a reusable custom component function (`<MyComp />`).",
                        details = {
                            "Returns `fun(props?: table, children?: any): any` from the per-worker template cache.",
                            "You can also load `.lsx` components with `require(\"Layout\")` (resolves `Layout.lsx` or `templates/Layout.lsx`) or `require(\"templates.Layout\")`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.embed(path)",
                        summary = "Read and cache a site file (CSS, JS, SVG, HTML) as trusted `Twig.RawHtml` for direct inlining in LSX.",
                        details = {
                            "Resolves relative to the calling file's directory first (supporting `./` and `../` inside the site root), with a fallback to the site root for bare paths. Prefix with `/` for explicit site-root paths.",
                            "Works directly inside `<style>`, `<script>`, and HTML elements without `twig.raw()`. Supports `tostring(...)`.",
                            "Cached up to 256 files per worker state and automatically refreshed on hot reload.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.raw(html)",
                        summary = "Wrap a trusted HTML string so LSX renders it without escaping.",
                        details = {
                            "`html`: must be a `string`; raises a Lua error otherwise.",
                            "Required for inserting nested `twig.render` output, `twig.datastar.script()`, or dynamic content inside `<script>` and `<style>`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.datastar.script()",
                        summary = "Return the script tags for Twig's bundled Datastar v1.0.5 client and, in `--debug` mode, the built-in Datastar Inspector.",
                        details = {
                            "Always includes the bundled client at `/_twig/datastar-1.0.5.js`. When Twig starts with `--debug`, also includes `/_twig/datastar-inspector.js` (Twig's built-in inspector, or a site-local `datastar-inspector.js` beside `main.lua` if present).",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.datastar.signals(request)",
                        summary = "Return the decoded Datastar signals table for `request`, or `nil` for ordinary requests.",
                        details = {
                            "Equivalent to reading `request.signals`.",
                            "JSON `null` values in signals are represented by `twig.json_null`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.datastar.stream(callback)",
                        summary = "Mark a callback `fun(patch)` as an SSE response stream.",
                        details = {
                            "`patch(html, delay_ms?)`: sends a `datastar-patch-elements` event after an optional nonnegative delay in milliseconds.",
                            "Closes the stream when `callback` returns.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.log(...)",
                        summary = "Write a site log message to the server log (`info(site): ...`). Also exposes leveled helpers `twig.log.debug(...)`, `twig.log.info(...)`, `twig.log.warn(...)`, and `twig.log.error(...)` (aliased as `twig.log.err`).",
                        details = {
                            "Multiple arguments are converted with `tostring` and joined with spaces.",
                            "`twig.log.debug(...)` only emits output when the server is started with `--debug`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.db.open(dsn)",
                        summary = "Open a SQLite3 database (`\"app.db\"`, `\"sqlite:app.db\"`, `\":memory:\"`) or connect to PostgreSQL (`\"postgres://...\"`, `\"postgresql://...\"`).",
                        details = {
                            "Returns a `Twig.Db` handle with `:query(sql, ...)`, `:one(sql, ...)`, `:exec(sql, ...)`, `:transaction(fn)`, `:driver()`, and `:close()`.",
                            "Supports both `?` and `$1` placeholders across SQLite and PostgreSQL.",
                            "Connections close automatically on garbage collection or Lua `<close>`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.db.null",
                        summary = "Lightuserdata sentinel for binding explicit SQL `NULL` inside parameter tables.",
                        details = {
                            "Both `twig.db.null` and `twig.json_null` bind as SQL `NULL`.",
                        },
                    },
                    {
                        kind = "api",
                        signature = "twig.json(value, status?)",
                        summary = "Return an application/json response table. The status defaults to 200.",
                        details = { "Set additional headers on the returned table before returning it from a route." },
                    },
                    {
                        kind = "api",
                        signature = "twig.json.encode(value)",
                        summary = "Encode a Lua value as JSON text, or raise a Lua error for invalid values.",
                        details = { "Use `twig.json.null` for explicit null and `twig.json.array()` for an empty array." },
                    },
                    {
                        kind = "api",
                        signature = "twig.json.decode(source)",
                        summary = "Decode JSON text into a Lua value. Invalid JSON returns nil and an error message.",
                        details = { "Explicit JSON null returns `twig.json.null`." },
                    },
                    {
                        kind = "api",
                        signature = "twig.json.array(values?)",
                        summary = "Mark a table as a JSON array, or create an empty array when called without arguments.",
                        details = { "When encoding, the table must have dense integer keys starting at 1." },
                    },
                    {
                        kind = "api",
                        signature = "twig.json.null / twig.json_null",
                        summary = "Lightuserdata sentinel representing JSON `null` in decoded JSON and Datastar signals.",
                        details = {
                            "Compare with `value == twig.json_null` to distinguish explicit `null` from absent keys (`nil`).",
                        },
                    },
                },
            },
            {
                id = "types-summary",
                title = "Data structures",
                blocks = {
                    {
                        kind = "code",
                        lang = "lua",
                        label = "types/twig.d.lua (excerpt)",
                        code = [[---@class Twig.Request
---@field method Twig.Method
---@field path string
---@field params table<string, string?>
---@field query table<string, string?>
---@field headers table<string, string?>
---@field body string
---@field form table<string, string?>
---@field signals? Twig.Signals

---@class Twig.Response
---@field status? integer
---@field body? string|number
---@field headers? table<string, string|string[]>]],
                    },
                },
            },
        },
    },
}

M.by_path = {}
M.groups = {}

local group_map = {}
for index, page in ipairs(M.pages) do
    page.index = index
    page.prev = M.pages[index - 1]
    if page.prev then
        page.prev.next = page
    end
    M.by_path[page.path] = page

    local group = group_map[page.group]
    if not group then
        group = { name = page.group, pages = {} }
        group_map[page.group] = group
        M.groups[#M.groups + 1] = group
    end
    group.pages[#group.pages + 1] = page
end

local function block_text(block)
    if block.kind == "p" or block.kind == "note" then
        return (block.title and (block.title .. " ") or "") .. (block.text or "")
    elseif block.kind == "code" then
        return (block.label and (block.label .. " ") or "") .. (block.code or "")
    elseif block.kind == "list" then
        return table.concat(block.items, " ")
    elseif block.kind == "table" then
        local parts = { table.concat(block.headers, " ") }
        for _, row in ipairs(block.rows) do
            parts[#parts + 1] = table.concat(row, " ")
        end
        return table.concat(parts, " ")
    elseif block.kind == "api" then
        return block.signature .. " " .. block.summary .. " " .. table.concat(block.details or {}, " ")
    elseif block.kind == "links" then
        local parts = {}
        for _, item in ipairs(block.items) do
            parts[#parts + 1] = item.title .. " " .. item.desc
        end
        return table.concat(parts, " ")
    end
    return ""
end

local function strip_backticks(text)
    return (text:gsub("`", ""))
end

local search_index = {}
for _, page in ipairs(M.pages) do
    for _, section in ipairs(page.sections) do
        local parts = { page.title, page.summary, section.title }
        local snippet = ""
        for _, block in ipairs(section.blocks) do
            local raw = block_text(block)
            parts[#parts + 1] = raw
            if snippet == "" and (block.kind == "p" or block.kind == "api") then
                snippet = strip_backticks(block.kind == "api" and block.summary or block.text)
            end
        end
        if snippet == "" then
            snippet = page.summary
        end
        if #snippet > 150 then
            snippet = snippet:sub(1, 147) .. "..."
        end
        search_index[#search_index + 1] = {
            page_title = page.title,
            section_title = section.title,
            href = page.path .. "#" .. section.id,
            snippet = snippet,
            haystack = strip_backticks(table.concat(parts, " ")):lower(),
            title_lower = (page.title .. " " .. section.title):lower(),
        }
    end
end

function M.search(raw_query)
    local query = (raw_query or ""):match("^%s*(.-)%s*$")
    if query == "" then
        return {}
    end

    local terms = {}
    for term in query:lower():gmatch("%S+") do
        terms[#terms + 1] = term
    end
    if #terms == 0 then
        return {}
    end

    local matches = {}
    for _, entry in ipairs(search_index) do
        local ok = true
        local score = 0
        for _, term in ipairs(terms) do
            if not entry.haystack:find(term, 1, true) then
                ok = false
                break
            end
            if entry.title_lower:find(term, 1, true) then
                score = score + 3
            else
                score = score + 1
            end
        end
        if ok then
            matches[#matches + 1] = {
                page_title = entry.page_title,
                section_title = entry.section_title,
                href = entry.href,
                snippet = entry.snippet,
                score = score,
            }
        end
    end

    table.sort(matches, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        return a.page_title < b.page_title
    end)

    return matches
end

return M
