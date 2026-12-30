# Blog

A Zig web server with Lua routes, LSX templates, and static file serving.

## Build and run

Use Zig 0.17.1 and check out `zlua` alongside this repository at `../zlua`. The Nix development shell provides Zig, ZLS, and LuaLS.

```sh
nix develop
zig build
zig build test
zig build run -- init my-site
zig build run -- --debug my-site
```

`twig init [dir]` scaffolds `main.lua`, `config.lua`, `templates/index.lsx`, and `static/style.css` without overwriting existing files, and syncs embedded Twig LuaLS type definitions to `~/.cache/twig/lsp-types`. The simple example listens on port 6969. A site needs a `main.lua` entry point. Its optional `config.lua` can set `address` and `port`, which default to `127.0.0.1:8000`.

## Lua and LSX editor support

Open the repository root in an editor configured for LuaLS. The root `.luarc.json` loads the Twig definitions so `require("twig")` resolves in Lua files and route handlers get request and response types. Run `twig lsp` as an editor language server for `.lsx` files to get LSX syntax diagnostics, completions and hover docs for `twig.*`, HTML5 tags (with MDN links), Datastar attributes, and local/workspace LSX components, go-to-definition on components and `require` / `twig.component` / `twig.render` / `twig.embed` paths, and LuaLS forwarding.

For a site in a separate workspace, `twig lsp` and `twig init` automatically keep `~/.cache/twig/lsp-types` synced with the embedded definitions so individual repos don't need a committed `types/twig.d.lua`. You can also export them manually with `twig types > types/twig.d.lua`. Twig provides the actual module when it runs the site.

## Twig demo sites

| Demo | What it shows | Local address |
| --- | --- | --- |
| The Long Way | A field journal with an article index, individual dispatches, and a locally served cover photo | `http://127.0.0.1:6970` |
| Common Kiln | A ceramics studio with a filterable schedule and a booking form that shows validation and redirects | `http://127.0.0.1:6971` |
| Interline | An interactive departures board with a live station simulation streamed from Twig | `http://127.0.0.1:6972` |
| Flask-style routing | Hello World, a URL parameter, GET and POST on the same URL, and a deliberate Lua error | `http://127.0.0.1:6973` |
| Flask-style templates | An LSX greeting, static CSS, and a deliberate missing-template error | `http://127.0.0.1:6974` |
| JSON API | JSON responses, request decoding, and input validation | `http://127.0.0.1:6976` |
| Relay | A Datastar incident desk with live search, SQLite-backed triage, and a cancellable alert drill | `http://127.0.0.1:6977` |
| Drive | A cloud file manager with nested folders, SQLite blob uploads/downloads, inline editing, starring, and trash | `http://127.0.0.1:6978` |

Run each demo in its own terminal.

```sh
zig build run -- examples/field-journal
zig build run -- examples/common-kiln
zig build run -- examples/interline
zig build run -- --debug examples/flask_routing
zig build run -- --debug examples/flask_templates
zig build run -- examples/json-api
zig build run -- examples/relay
zig build run -- examples/drive
```

The two Flask-style demos adapt the routing, HTTP methods, templates, and static-file examples to Lua and LSX. [Flask quickstart](https://flask.palletsprojects.com/en/stable/quickstart/)

## Lua requests and responses

A handler receives a request table with `method`, `path`, `params`, `query`, `headers`, `body`, and `form`. The path omits the query string. Route captures keep their URL encoding. Query values and URL-encoded form fields decode percent escapes and convert `+` to a space. Header names are lowercase. If a query field, form field, or header appears more than once, its last value wins.

Twig reads up to 1 MiB of raw request body, including chunked bodies, and gives the body reader ten seconds. It returns `413` for larger bodies and `408` if reading the body times out. The `form` table is populated for `application/x-www-form-urlencoded` requests.

Handlers can return a string or a table with optional `status`, `body`, and `headers` fields. The status defaults to `200`. Use an array of strings for a response header that needs multiple values, such as `Set-Cookie`.

```lua
twig.post("/contact", function(request)
    if not request.form.email or request.form.email == "" then
        return {
            status = 422,
            body = "An email address is required.",
            headers = { ["Content-Type"] = "text/plain; charset=utf-8" },
        }
    end
    return twig.redirect("/contact?submitted=1", 303)
end)
```

Twig tries literal path segments before parameters and wildcards, then checks the method on the best matching path. An explicit `HEAD` route takes precedence over the `GET` fallback. A method mismatch returns `405` with `Allow`. Missing routes and static files return `404`.

### Named routes and error pages

Pass a unique name as the last argument to `twig.get`, `twig.post`, or `twig.route`. Use `twig.url_for(name, params?, query?)` to build a site-relative URL from unencoded values. Pass `nil` for `params` to supply only query fields. `twig.redirect(location, status?)` returns a response with a `Location` header and defaults to `302`.

```lua
twig.get("/articles/:slug", show_article, "article")
-- /articles/first%20post?preview=true
local url = twig.url_for("article", { slug = "first post" }, { preview = true })

twig.error_handler(404, function(request)
    return twig.render("templates/404.lsx", { path = request.path })
end)
```

Register `twig.error_handler(404, handler)` for unmatched routes and missing static files, or `twig.error_handler(500, handler)` for server-generated errors such as a failed route handler. The callback receives the request and its response defaults to the registered status. Twig falls back to its built-in page if the callback fails. Debug mode shows the traceback for handler failures.

### Testing a site

Run `twig test path/to/site` to execute the site's `test.lua`. The script receives an in-memory HTTP client as its first argument. It can call `client:get(path, options?)`, `client:post(path, options?)`, or `client:request(method, path, options?)`. Responses include `status`, `body`, and lowercase `headers`. Use `follow_redirects = true` to follow site-relative redirects such as `/contact?submitted=1`.

```lua
local client = ...
local response = client:post("/contact", { form = { email = "ada@example.com" } })
assert(response.status == 303)
assert(response.headers.location == "/contact?submitted=1")
```

Run the [Common Kiln booking test](examples/common-kiln/test.lua) with `zig build run -- test examples/common-kiln`.

## JSON requests and responses

Return `twig.json(value, status)` from a handler to send an `application/json` response. The status defaults to `200`. Use `twig.json.decode(request.body)` to read JSON input and check the second return value for a parsing error.

```lua
local twig = require("twig")

twig.post("/echo", function(request)
    local value, err = twig.json.decode(request.body)
    if err then
        return twig.json({ error = "Malformed JSON" }, 400)
    end
    return twig.json(value)
end)
```

Use `twig.json.encode(value)` when you only need JSON text. `twig.json.null` is the same sentinel as `twig.json_null`. An empty Lua table encodes as `{}`, and `twig.json.array()` creates an empty array that encodes as `[]`. Try the [JSON API example](examples/json-api/main.lua) for content-type checks and field validation.

## Static files

Files and nested directories inside the site's `static` directory are routed automatically at `/` (for example, `static/style.css` at `/style.css` and `static/images/logo.png` at `/images/logo.png`), skipping hidden paths and symlinks; explicit routes in `main.lua` take precedence. You can also call `twig.static("/assets", "static")` to serve any site-relative directory under a custom URL prefix. Twig streams regular files and returns an ETag. Requests with a matching `If-None-Match` receive `304 Not Modified`. Paths inside a static directory cannot traverse symlinks.

## LSX templates, components, and `twig.embed`

LSX escapes interpolated strings in text and dynamic HTML attributes. Standard HTML5 void elements (`<meta>`, `<link>`, `<img>`, `<input>`, `<br>`, `<hr>`, etc.) do not require a trailing `/>`. Pass trusted markup to `twig.raw(html)` when you want to insert an HTML string without escaping, such as output from a nested `twig.render` call or `twig.datastar.script()`.

Reusable components can be defined inline as capitalized functions (`local function Card(props, children) ... end`) or in their own `.lsx` files and imported with `require("Layout")` (which resolves `Layout.lsx` or `templates/Layout.lsx`) or `twig.component("templates/Layout.lsx")`. Use `twig.embed(path)` to inline local CSS, JS, SVG, or HTML files (resolved relative to the calling file, cached per reload, and returned as `Twig.RawHtml`):

```lua
-- templates/Layout.lsx
local twig = require("twig")
local props, children = ...

return <><!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <title>{ props.title }</title>
    <style>{ twig.embed("fonts.css") }</style>
</head>
<body>
    <main>{ children }</main>
</body>
</html>
</>
```

```lua
-- templates/index.lsx
local Layout = require("Layout")

return <Layout title="Home">
    <h1>Welcome</h1>
    <img src="/images/hero.jpg" alt="Hero">
</Layout>
```

Twig keeps up to 256 compiled templates and 256 embedded files per Lua state. A site reload clears both caches automatically when any file changes.

## Debug request errors

`--debug` (disable with `-/debug`) shows a read-only diagnostic page (with Rust-style LSX error snippets and Lua tracebacks) in the browser when a handler, template, or `main.lua` reload fails, enables browser live reload, logs HTTP requests with durations, and prints registered routes on startup. Try `/error` in the routing demo or `/template-error` in the templates demo. Twig returns HTTP 500 and continues serving requests. With debug mode off, Twig logs the error and serves the site's custom 500 response or its generic 500 page. Failures after a response stream starts also go to the server log. [Flask debugging guide](https://flask.palletsprojects.com/en/stable/debugging/)

## Datastar

Twig embeds Datastar v1.0.5 in the server binary and serves it at `/_twig/datastar-1.0.5.js`. Put the helper in your LSX template's `<head>`.

```lua
local twig = require("twig")
-- Inside the LSX <head>
{ twig.raw(twig.datastar.script()) }
```

The JavaScript and its license are vendored in `src/vendor/datastar`. The vendored bundle omits the upstream source-map reference. [Datastar v1.0.5](https://github.com/starfederation/datastar/releases/tag/v1.0.5)

Start Twig with `--debug` to load Twig's built-in Datastar Inspector automatically on pages that call `twig.datastar.script()`. Press `Alt+D` or click **Inspector** in the bottom-right corner to inspect and edit signals, apply JSON merge patches, view Datastar fetch and SSE patch events, and highlight `data-*` elements. Placing a custom `datastar-inspector.js` beside `main.lua` overrides the built-in inspector.

Use `twig.datastar.signals(request)` to read the decoded signal table from requests with `Datastar-Request: true`. Twig reads the `datastar` query field for GET, HEAD, and DELETE, or an `application/json` body for other methods. JSON objects and arrays become Lua tables, and JSON null becomes `twig.json_null`. The helper returns `nil` for ordinary requests and an empty table for Datastar requests without signals. Twig returns `400` for malformed signals.

Try [Relay](examples/relay/main.lua) at `http://127.0.0.1:6977`. Search for **webhook**, clear the search, then acknowledge and resolve the checkout incident. Run **Cache degradation** under **Alert drill** and watch Twig stream the steps. Open the incident created by the drill to see it in the queue. Use **Stop updates** to cancel a running stream.

Relay uses `data-bind` for browser signals and sends them to Lua handlers with Datastar's `@get` and `@post` actions. Twig renders LSX fragments for the queue, selected incident, totals, and drill progress. SQLite stores incident state in `examples/relay/relay.sqlite`, so changes survive a page reload or server restart. Search, filters, and triage actions also work with ordinary links and forms when JavaScript is disabled. [Datastar backend requests](https://data-star.dev/guide/backend_requests)

In Interline, choose **Ridge**, open **Summit Falls**, and track the train. Click **Run simulation** to watch the platform change in the timetable, journey panel, and service feed. You can stop or replay the stream, then switch lines or refresh the board to inspect the current simulated departures. Datastar keeps the tracking signal in the browser while Twig renders each update.

The simulation returns `twig.datastar.stream(function(patch) ... end)` from a route. Each `patch(html)` call flushes an SSE event. Pass a second argument for a delay in milliseconds before sending that patch. Twig closes the stream when the callback returns. While a stream is open it occupies one worker. By default, streams can use up to a quarter of the workers. Set `max_streams` in `config.lua` to change that limit. Twig keeps at least one worker available for ordinary requests and returns `503` with `Retry-After` when the stream limit is reached. [Datastar SSE reference](https://data-star.dev/reference/sse_events)

## Hot reload on file changes

```sh
zig build run -- examples/simple
```

Twig always scans the site directory every 250 ms, including nested directories, detecting edits, additions, replacements, and deletions. It skips hidden files and directories (names starting with `.`) and SQLite database/WAL/SHM/journal files, and does not follow symlinks inside the site. Each Lua state reloads its routes the next time it handles a request and keeps its previous state if loading or running `main.lua` fails. With `--debug`, open browser tabs reload automatically and `main.lua` reload errors are shown in the browser. Restart the server after changing settings in `config.lua`.

## Connection timeouts and shutdown

On Unix, Twig parks idle connections in a POSIX poll loop and closes them after five seconds. It gives request headers five seconds and a stalled write five seconds. Windows uses timed standard-library I/O, with a one-second idle timeout between keep-alive requests. Route registration accepts up to 128 path segments.

Twig admits up to 4,096 connections at a time. At capacity, new connections wait in the operating system's listen backlog. On Unix, readable connections wait in the poller until a worker has room to take them.

On Unix, SIGINT or SIGTERM stops accepting connections, closes queued connections, and gives in-flight requests up to ten seconds to finish. On Windows, Ctrl+C and Ctrl+Break initiate the same drain.

## Run under systemd

On Linux, copy the built binary to `~/twig`, put the site in `~/site`, and save this unit as `~/.config/systemd/user/twig.service`.

```ini
[Unit]
Description=Twig
After=network.target

[Service]
ExecStart=%h/twig %h/site
WorkingDirectory=%h/site
Restart=on-failure

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now twig
systemctl --user status twig
journalctl --user -u twig.service -f
```

Run `sudo loginctl enable-linger "$USER"` if the service should run when you are logged out.
