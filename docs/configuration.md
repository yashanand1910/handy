# Configuration

agentd reads `~/.config/agentd/`:

| File | What |
| --- | --- |
| `token` | The bearer token every request needs (`agentd setup` creates it) |
| `name` | This machine's name in the app (default: the hostname) |
| `config.json` | Optional features, below |
| `apns.p8`, `apns.env` | Your own APNs key, if you build the app yourself ([Notifications](notifications.md)) |

State lives in `~/.local/state/agentd/` (hosted sessions, queued replies, push tokens).
Logs: `journalctl --user -u agentd`.

## config.json

Every key is optional; a feature without its key is off, and the app says how to turn it on.

```json
{
  "domain": "example.dev",
  "dotfiles": "~/code/dotfiles",
  "spawn": {
    "keyName": "my-key",
    "sshKey": "~/.ssh/my-key",
    "namePrefix": "me-"
  },
  "relay": "https://handyrelay.yashanand.dev/push",
  "gateway": true
}
```

| Key | Turns on |
| --- | --- |
| `domain` | Your other machines, from Cloudflare tunnels named `handy-<name>.<domain>` ([Several machines](machines.md)) |
| `dotfiles` | A checkout whose `./update` **Update** also runs, reporting how it stands against its remote; with a `./publish`, **Publish images** ([Updating](update.md)) |
| `spawn` | **New machine**: launches an EC2 instance (AWS credentials, see [Keys](#keys)), imports `sshKey.pub` as key pair `keyName`, and sets it up ([Spawning machines](spawn.md)). Needs `domain`. **Terminate** first runs `~/code/dotfiles/scripts/nuke --yes` on the machine over SSH, if it's there, then ends instances tagged `handy=<name>` |
| `spawn.namePrefix` | Optional: new instances' EC2 `Name` tag is `<namePrefix><name>` |
| `spawn.bootstrap` | Optional: the URL of your own setup script for new machines |
| `gateway` | The model gateway, for [other models](models.md). `agentd gateway on` sets it |
| `relay` | Where notifications go when there's no `apns.p8` (the default is Handy's relay) |

Sessions run `claude` in your login shell (interactive), so they get what your shell's rc
file exports: API keys, `PATH`, `ANTHROPIC_BASE_URL`.

## Keys

agentd reads AWS credentials, `LINEAR_API_KEY`, `ARTIFICIAL_ANALYSIS_API_KEY` and
`OPENROUTER_API_KEY` from `~/.oh-my-zsh/custom/env.zsh` if it exists, otherwise from your
login shell's environment. AWS also works with `~/.aws/credentials`.

## Claude Code settings

`agentd setup` installs agentd's hooks into `~/.claude/settings.json`. agentd also keeps
`modelPicker` there up to date: only Claude models, unless a model gateway is set with
`ANTHROPIC_BASE_URL` (agentd's own: [Other models](models.md)).
