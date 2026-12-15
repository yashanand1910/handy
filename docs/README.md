# Getting started

Handy has two halves: **agentd**, a small server on each machine where your coding agents
run, and a client: the **Handy** app on iPhone and iPad, or **handy.nvim** in Neovim.

<p align="center">
  <img src="images/list.png" width="30%" alt="Sessions on Home">
  <img src="images/chat.png" width="30%" alt="Reading a session and replying">
  <img src="images/asks.png" width="30%" alt="Answering a question">
</p>

## 1. Install agentd

On a Linux machine (x86-64 or ARM64) where [Claude Code](https://claude.com/claude-code) is
installed and logged in:

```sh
curl -fsSL https://handy.yashanand.dev/install | sh
```

The installer downloads agentd to `~/.local/bin`, checks its checksum, and runs
`agentd setup`, which:

- creates a token in `~/.config/agentd/token` (every request needs it),
- installs Claude Code hooks, so sessions you start in a terminal show up too,
- starts agentd as a systemd user service (`systemctl --user status agentd`).

Without systemd, start `agentd` under your service manager instead. On systemd,
run `loginctl enable-linger` once if agentd should keep running after you log out.

Prefer to build it? `go install github.com/yashanand1910/handy/agentd@latest` (Go 1.27),
then `agentd setup`.

**Neovim only?** Install [handy.nvim](https://github.com/yashanand1910/handy.nvim) on this
machine and run `:checkhealth handy`. Skip the phone setup below.

## 2. Reach it from your phone

agentd only listens on `127.0.0.1:7787`. Publish it over HTTPS with Tailscale or a
Cloudflare tunnel: see [Reaching your machine](reach.md).

## 3. Pair

```sh
agentd setup https://my-machine.example.ts.net
```

It prints a QR code. Scan it with your iPhone's Camera and Handy opens, paired. You can also
type the URL and token in the app (Welcome, then *Enter URL and token*). Pairings sync to
your other devices through iCloud Keychain.

## 4. Fill the gaps

Each machine tells the app and handy.nvim what it's missing, with the command that fixes
it: on Home and in a machine's info sheet, and in `:checkhealth handy`. For example:

| Missing | What you lose | Fix |
| --- | --- | --- |
| tmux | Jump in (open a session's terminal) | install tmux |
| GitHub CLI | New session's repo list and cloning | `gh auth login` |
| Claude Code hooks | sessions started in a terminal | `agentd install-hooks` |
| `domain` | your other machines | [Several machines](machines.md) |

Jump in also needs the Rootshell app, with a connection profile named like each machine
(Handy opens the session's tmux pane in it), and one Shortcut that the app walks you through
the first time.

## More

- [Several machines](machines.md)
- [Configuration](configuration.md)
- [Notifications](notifications.md)
- [Building the app yourself](building.md)
- [agentd's API](https://github.com/yashanand1910/handy/blob/main/agentd/README.md)
