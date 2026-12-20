# Spawning machines

Handy can launch new machines on EC2 and terminate them. It's off until you set `spawn` in
`~/.config/agentd/config.json`: see [Configuration](configuration.md#configjson).

The bootstrap script you point it at runs on the new instance as `bash bootstrap <name>`
and should install agentd (the [installer](README.md#1-install-agentd) does) and publish the
machine as `handy-<name>.<domain>` so the others find it.

agentd copies the rest from the machine doing the spawn, so the bootstrap needn't: the
token, `apns.p8` and `apns.env`, `~/.cloudflared/cert.pem`, `~/.docker/config.json` (if
present), `~/.oh-my-zsh/custom/env.zsh` and `~/.config/agentd/account.json`. These are
secrets, and they go to your new machine.

**Terminate** first runs `scripts/nuke --yes` from your `dotfiles` checkout (same path under home) on the machine over SSH, if
it's there, then terminates the instance.
