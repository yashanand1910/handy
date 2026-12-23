# Spawning machines

Handy can launch new machines on EC2 and terminate them. It's off until you set `domain`
and `spawn` in `~/.config/agentd/config.json` (see [Configuration](configuration.md#configjson)
and [Several machines](machines.md)); this machine needs the AWS CLI's credentials and a
`cloudflared tunnel login`.

```json
{ "domain": "example.dev", "spawn": { "keyName": "my-key", "sshKey": "~/.ssh/my-key" } }
```

A new machine runs Ubuntu 24.04. By default [`scripts/spawn`](https://github.com/yashanand1910/handy/blob/main/scripts/spawn) sets it up:
Claude Code, the tunnel `handy-<name>` and agentd. Sign Claude Code in once over SSH (run
`claude`), unless you keep `CLAUDE_CODE_OAUTH_TOKEN` in `~/.oh-my-zsh/custom/env.zsh`, which
is copied over.

## Your own bootstrap

Set `spawn.bootstrap` to the URL of a script. It runs on the new instance as
`bash bootstrap <name>` with `HANDY_DOMAIN` set, and has to install agentd (the
[installer](README.md#1-install-agentd) does) and publish the machine as
`handy-<name>.<domain>`. Lines starting `==> ` show as progress.

## What is copied to it

agentd copies these from the machine doing the spawn, where they exist: the token,
`apns.p8` and `apns.env`, `~/.cloudflared/cert.pem`, `~/.docker/config.json`,
`~/.oh-my-zsh/custom/env.zsh` and `~/.config/agentd/account.json`. They are secrets, and
they go to your new machine.

**Terminate** first runs `scripts/nuke --yes` from your `dotfiles` checkout (same path under
home) on the machine over SSH, if it's there, then terminates the instance.
