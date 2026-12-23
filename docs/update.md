# Updating machines

**Update** in a machine's menu brings Claude Code up to date (`claude update`), then installs
the latest agentd release with the [installer](README.md#1-install-agentd), which restarts
it. Running sessions carry on. Without systemd, restart agentd yourself afterwards.

If you keep your machine's setup in a dotfiles repo, set `dotfiles` in
`~/.config/agentd/config.json` ([Configuration](configuration.md#configjson)). With an
`./update` script there, Update runs it next, with its steps (lines starting `==> `) as
progress, and the menu shows how the checkout stands against its remote. With a `./publish`
script, the menu also has **Publish images**, which runs it.
