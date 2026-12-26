# Getting started

Work with your coding agents beside your code in **handy.nvim**. When you step away, the
**Handy** app on your iPhone or iPad becomes the remote for the same sessions: see what each
one is doing, answer its questions, reply. Back at a keyboard, **Jump in** opens the
session's tmux pane in Rootshell, right where it left off. What you've typed and not sent
follows you too: stop on one device and carry on in the input box on another.

What makes that work is **agentd**, a small server on each Linux machine. It keeps sessions
running when you close Neovim, and with it on several machines they all work at once and show
up in one list. Start with one machine. Only want the Neovim plugin? Skip the phone steps.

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
- installs Claude Code hooks into `~/.claude/settings.json`, so sessions you start in a
  terminal show up too,
- starts agentd as a systemd user service (`systemctl --user status agentd`) and tries
  `loginctl enable-linger`, so it keeps running after you log out,
- prints the machine's name in the app (change it in `~/.config/agentd/name`).

agentd also keeps `modelPicker` in `~/.claude/settings.json` up to date: the models Claude
Code's picker offers (only Claude models until you turn on [other models](models.md)).

Without systemd, start `agentd` under your service manager instead. Rerunning
`agentd setup` restarts the service, so it picks up a new binary.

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

The URL must start with `https://`. It prints a QR code. Scan it with your iPhone's Camera and Handy opens, paired. You can also
type the URL and token in the app (Welcome, then *Enter URL and token*). Pairings sync to
your other devices through iCloud Keychain.

## 4. Fill the gaps

Each machine tells the app and handy.nvim what it's missing, with the command that fixes
it: on Home and in a machine's info sheet, and in `:checkhealth handy`. For example:

| Missing | What you lose | Fix |
| --- | --- | --- |
| Claude Code login | every session | run `claude`, then `/login` |
| tmux, Neovim with handy.nvim | Jump in (open a session's terminal) | install tmux and [handy.nvim](https://github.com/yashanand1910/handy.nvim) |
| GitHub CLI | your GitHub repos in New session, and cloning | `gh auth login` |
| Claude Code hooks | sessions started in a terminal | `agentd install-hooks` |
| `domain` | your other machines | [Several machines](machines.md) |

Jump in needs tmux, Neovim with handy.nvim (sessions started from the app open in it), the
Rootshell app with a connection profile named like each machine (Handy opens the session's
tmux pane in it), and one Shortcut that the app walks you through the first time.

New session lists the git checkouts under `~/code` (one or two levels down) and the repos
where sessions and tmux windows already run. Repos you clone from it go to `~/code`.

## Uninstall

```sh
agentd uninstall
```

It removes the service and agentd's Claude Code hooks. Then delete `~/.local/bin/agentd`,
and `~/.config/agentd` and `~/.local/state/agentd` if you don't want to keep the token and
state.

## More

- [Other models](models.md)
- [Several machines](machines.md)
- [Configuration](configuration.md)
- [Notifications](notifications.md)
- [Building the app yourself](building.md)
- [agentd's API](https://github.com/yashanand1910/handy/blob/main/agentd/README.md)
