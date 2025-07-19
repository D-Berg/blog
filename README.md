# Blog

## Commands systemctl

```~/.config/systemd/user/blog.service
[Unit]
Description=Blog
After=network.target

[Service]
ExecStart=/home/orion./blog
WorkingDirectory=/home/orion
Restart=Always
# User=orion

[Install]
WantedBy=multi-user.target
```
---

then run 

```bash
systemctl --user daemon-reload
systemctl --user enable blog
systemctl --user start blog
```

```sh
sudo loginctl enable-linger orion
```

to check status you can run `systemctl status blog` or `sudo journalctl -u blog.service -f`.

## Other useful commands

- check listeners `sudo lsof -i -P -n | grep LISTEN`

## Firewall (ufw)
- `ufw enable`
- `ufw status`
- `ufw 443/tcp`



# TODO 

## Gracefull shutdown

```
[Unit]
Description=My Web Server
After=network.target

[Service]
ExecStart=/usr/bin/my-web-server
Restart=on-failure
# Optional: explicitly define how to stop
ExecStop=/bin/kill -s SIGTERM $MAINPID
# Give it time to shut down cleanly
TimeoutStopSec=10
KillMode=process
KillSignal=SIGTERM

[Install]
WantedBy=multi-user.target
```

and add a signal handler in zig code
