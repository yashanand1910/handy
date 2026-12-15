# Several machines

Every machine uses the same token. Install agentd on the next machine, copy
`~/.config/agentd/token` over from the first, and run `systemctl --user restart agentd`.
Give each machine a name in `~/.config/agentd/name` (default: its hostname).

## Automatic, with Cloudflare tunnels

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

Pair each machine in the app (its own QR code from `agentd setup <url>`). Machines that
aren't tunnels don't know about each other, so handy.nvim shows only the machine it runs on.
