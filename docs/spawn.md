# Spawning machines

Handy can launch new machines on EC2 and terminate them. It's off until you set `spawn` in
`~/.config/agentd/config.json`: see [Configuration](configuration.md#configjson).

The bootstrap script you point it at runs on the new instance as `bash bootstrap <name>`
and should install agentd (the [installer](README.md#1-install-agentd) does), copy the token,
and publish the machine as `handy-<name>.<domain>` so the others find it.
