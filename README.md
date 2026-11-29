# Blog

A Zig web server with Lua routes, LSX templates, and static file serving.

## Build and run

Use Zig 0.17.1 and check out `zlua` alongside this repository at `../zlua`. The Nix development shell provides Zig and ZLS.

```sh
nix develop
zig build
zig build test
zig build run -- examples/simple
```

The simple example listens on port 6969. A site needs a `main.lua` entry point. Its optional `config.lua` can set `address` and `port`, which default to `127.0.0.1:8000`.

## Twig demo sites

| Demo | What it shows | Local address |
| --- | --- | --- |
| The Long Way | A field journal with an article index, individual dispatches, and a locally served cover photo | `http://127.0.0.1:6970` |
| Common Kiln | A ceramics studio with a server-rendered schedule, format filters, and class details | `http://127.0.0.1:6971` |
| Interline | An interactive departures board with a live station simulation streamed from Twig | `http://127.0.0.1:6972` |
| Flask-style routing | Hello World, a URL parameter, GET and POST on the same URL, and a deliberate Lua error | `http://127.0.0.1:6973` |
| Flask-style templates | An LSX greeting, static CSS, and a deliberate missing-template error | `http://127.0.0.1:6974` |

Run each demo in its own terminal.

```sh
zig build run -- --watch examples/field-journal
zig build run -- --watch examples/common-kiln
zig build run -- --watch examples/interline
zig build run -- --debug examples/flask_routing
zig build run -- --debug examples/flask_templates
```

The two Flask-style demos adapt the routing, HTTP methods, templates, and static-file examples to Lua and LSX. [Flask quickstart](https://flask.palletsprojects.com/en/stable/quickstart/)

## Debug request errors

`--debug` enables file watching and shows a read-only Lua traceback in the browser when a handler or LSX template fails. Try `/error` in the routing demo or `/template-error` in the templates demo. Twig returns HTTP 500 and continues serving requests. With debug mode off, browsers receive a generic 500 page and the error goes to the server log. Failures after a response stream starts also go to the server log. [Flask debugging guide](https://flask.palletsprojects.com/en/stable/debugging/)

## Datastar

Twig embeds Datastar v1.0.5 in the server binary and serves it at `/_twig/datastar-1.0.5.js`. Put the helper in your LSX template's `<head>`.

```lua
{ require("twig").datastar() }
```

The JavaScript and its license are vendored in `src/vendor/datastar`. The vendored bundle omits the upstream source-map reference. [Datastar v1.0.5](https://github.com/starfederation/datastar/releases/tag/v1.0.5)

In Interline, choose **Ridge**, open **Summit Falls**, and track the train. Click **Run simulation** to watch the platform change in the timetable, journey panel, and service feed. You can stop or replay the stream, then switch lines or refresh the board to inspect the current simulated departures. Datastar keeps the tracking signal in the browser while Twig renders each update.

The simulation returns `twig.datastar_stream(function(patch) ... end)` from a route. Each `patch(html)` call flushes an SSE event. Pass a second argument for a delay in milliseconds before sending that patch. Twig closes the stream when the callback returns. [Datastar SSE reference](https://data-star.dev/reference/sse_events)

## Watch files during development

```sh
zig build run -- --watch examples/simple
```

On Linux and macOS, `--watch` scans the site directory every 250 ms, including nested directories. It detects edits, additions, replacements, and deletions. It skips `.git` directories and does not follow symlinks inside the site. Each HTTP worker reloads its Lua routes on its next request and keeps its previous Lua state if loading or running `main.lua` fails. Refresh the browser to see changes. Restart the server after changing the listener address or port in `config.lua`.

## Run under systemd

On Linux, copy the built binary to `~/blog`, put the site in `~/site`, and save this unit as `~/.config/systemd/user/blog.service`.

```ini
[Unit]
Description=Blog
After=network.target

[Service]
ExecStart=%h/blog %h/site
WorkingDirectory=%h/site
Restart=on-failure

[Install]
WantedBy=default.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now blog
systemctl --user status blog
journalctl --user -u blog.service -f
```

Run `sudo loginctl enable-linger "$USER"` if the service should run when you are logged out.
