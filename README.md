# Blog

## Commands systemctl

```/etc/systemd/system/blog.service
[Unit]
Description=Blog
After=network.target

[Service]
ExecStart=/root/./blog
Restart=Always
User=root

[Install]
WantedBy=multi-user.target
```

then run 

```bash
systemctl daemon-reload
systemctl enable blog
systemctl start blog
```

to check status you can run `systemctl status blog` or `sudo journalctl -u blog.service -f`.

## Other useful commands

- check listeners `sudo lsof -i -P -n | grep LISTEN`

## Firewall (ufw)
- `ufw enable`
- `ufw status`
- `ufw 443/tcp`

