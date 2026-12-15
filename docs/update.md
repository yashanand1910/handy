# Updating machines

If you keep your machine's setup in a dotfiles repo with an `./update` script, set
`dotfiles` in `~/.config/agentd/config.json` ([Configuration](configuration.md#configjson)).
Each machine's menu then shows how its checkout stands against the remote, and **Update**
runs `./update` there, with its steps (lines starting `==> `) as progress.
