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
    "bootstrap": "https://example.dev/bootstrap"
  },
  "relay": "https://handyrelay.yashanand.dev/push"
}
```

| Key | Turns on |
| --- | --- |
| `domain` | Your other machines, from Cloudflare tunnels named `handy-<name>.<domain>` ([Several machines](machines.md)) |
| `dotfiles` | **Update** in a machine's menu: runs `./update` in that checkout and reports how it stands against its remote. **Publish images** runs `./publish` |
| `spawn` | **New machine**: launches an EC2 instance (AWS credentials from your shell), imports `sshKey.pub` as key pair `keyName`, and runs `bash bootstrap <name>` on it, which should install agentd. **Terminate** ends instances tagged `handy=<name>` |
| `relay` | Where notifications go when there's no `apns.p8` (the default is Handy's relay) |

Sessions run `claude` in your login shell (interactive), so they get what your shell's rc
file exports: API keys, `PATH`, a model gateway's `ANTHROPIC_BASE_URL`.
