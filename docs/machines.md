# Several machines

Install agentd on each machine. Give each a unique name in `~/.config/agentd/name`
(default: its hostname). Restart agentd after changing a name or setting.

## Automatic, with Cloudflare tunnels

Automatic discovery requires a shared token within your group. On each new machine,
use the same `~/.config/agentd/token` as the first before restarting agentd.

If each machine's tunnel is named `handy-<name>` (the same `<name>` as in
`~/.config/agentd/name`) and published as `handy-<name>.<domain>`, set the domain on every
machine:

```json
// ~/.config/agentd/config.json
{ "domain": "example.dev" }
```

and run `systemctl --user restart agentd`. Each agentd then lists all your machines (from
`cloudflared tunnel list`, so each machine needs `cloudflared tunnel login` once), so pairing one machine in the app brings in the rest, and
handy.nvim's session picker shows every machine's sessions. New machines appear by
themselves.

## Any other way

Keep a separate token on each machine and scan each QR code from `agentd setup <url>`.
The app and widgets combine the results. Machines that
aren't tunnels don't know about each other, so handy.nvim shows only the machine it runs on.
