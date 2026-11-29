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

Run each demo in its own terminal.

```sh
zig build run -- --watch examples/field-journal
zig build run -- --watch examples/common-kiln
```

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
