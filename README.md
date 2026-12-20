<p align="center">
  <img src="branding/icon.png" width="112" alt="Handy icon">
</p>

<h1 align="center">Handy</h1>

<p align="center"><b>Your coding agents, in your pocket.</b><br>
Run Claude Code in Neovim at your desk. When you step away, your iPhone becomes its remote. When you're back, one tap puts you back in the terminal.</p>

<p align="center">
  <a href="https://handy.yashanand.dev/app">App Store (coming soon)</a> ·
  <a href="https://handy.yashanand.dev">Website</a> ·
  <a href="https://handy.yashanand.dev/docs/">Docs</a> ·
  <a href="https://github.com/yashanand1910/handy.nvim">handy.nvim</a>
</p>

## 1. At your desk: Neovim

[handy.nvim](https://github.com/yashanand1910/handy.nvim) is a Cursor-style agent pane for
Neovim, on Claude Code: chat beside your code, send it a selection, review its edits. The
session runs on your machine (agentd hosts it), not in the editor, so closing Neovim doesn't
stop it. It works on its own, no phone needed.

<p align="center"><img src="docs/images/nvim.png" width="100%" alt="Neovim with code on the left and a Claude Code chat on the right"></p>

## 2. Away from it: your phone is the remote

The same sessions, live on your iPhone or iPad. See what each one is doing, approve a
command, answer its questions with a tap, or send a photo. Your hands are free and your
agents keep going.

<p align="center">
  <img src="docs/images/list.png" width="30%" alt="Every session on every machine">
  <img src="docs/images/chat.png" width="30%" alt="A chat, replies streaming in">
  <img src="docs/images/asks.png" width="30%" alt="Answering questions with a tap">
</p>

A notification you can reply to arrives when a session finishes or needs you. A Live
Activity follows the work on the Lock Screen, and the Dynamic Island shows what's waiting.

<p align="center">
  <img src="docs/images/activity.png" width="46%" alt="Live Activity with sessions working and one waiting">
  <img src="docs/images/island.png" width="46%" alt="Compact and expanded Dynamic Island">
</p>

## 3. Back again: take over in one tap

Tap **Jump in** and Rootshell opens the session's tmux pane on your machine, with Neovim and
handy.nvim already on that chat. Keep typing where your phone left off.

<p align="center"><img src="docs/images/jump-in.png" width="100%" alt="Jump in: from the chat on the phone to the same session in tmux and Neovim"></p>

Needs tmux, Neovim with handy.nvim, the Rootshell app and one Shortcut the app sets up with you.

## Many machines, working at once

Run sessions on several machines at the same time: your workstation, a cloud GPU box, a
spare server. They all show up in one list, and a new session starts on whichever you pick.
If your dev setup lives in a dotfiles repo, Handy can spawn a new EC2 machine from your
phone, set it up from your dotfiles, and keep every machine in step with **Update**
([New machines](docs/spawn.md), [Update](docs/update.md)).

<p align="center">
  <img src="docs/images/new.png" width="30%" alt="New session across two machines">
  <img src="docs/images/machine.png" width="30%" alt="A machine's load, hardware and cost">
</p>
<p align="center"><img src="docs/images/spawn.png" width="60%" alt="Live Activity while a new machine is set up"></p>

## The right model for the job

Compare models on intelligence, Terminal-Bench, agent and coding benchmarks, price and
speed, then switch a chat to another one mid-conversation; the history stays. Claude models
work out of the box; GPT, Gemini and others through a model gateway. Your plan's limits and
when they reset sit on Home and on the Lock Screen.

<p align="center">
  <img src="docs/images/models.png" width="30%" alt="Models ranked by benchmark">
  <img src="docs/images/compare.png" width="30%" alt="Three models side by side">
  <img src="docs/images/usage.png" width="30%" alt="Plan limits and token usage">
</p>

## Why not just Remote Control?

Claude Code's Remote Control is the quickest way to steer one session from a browser.
Handy is built for days when your agents are doing the work, across all your machines.

| | Remote Control | Handy |
| --- | --- | --- |
| Which sessions | Ones started with Remote Control on | Every Claude Code session on your machines, past ones included |
| Back at a keyboard | A chat window | **Jump in**: the session's tmux pane, with Neovim on the same chat |
| Machines | Computers you set up yourself | Spawn new ones from your phone, update all from your dotfiles, see load and cost |
| Models | Anthropic only (no model gateway) | Compare models and switch a chat to GPT, Gemini and more, history intact |
| Login | Full claude.ai login on each machine | Also a `claude setup-token`, as on a fresh cloud machine |
| Your transcripts | A copy kept on Anthropic's servers | Only on your machines, reached over your own HTTPS link |
| On the Lock Screen | Push notifications | Notifications, Live Activities, Dynamic Island, plan limits |

## How it fits together

```
 iPhone / iPad ─┐                       ┌─ claude (session 1)
  (Handy app)   ├── HTTPS ── agentd ────┼─ claude (session 2)
 Neovim ────────┘   (token)  (per       └─ claude in your terminal (found by hooks)
  (handy.nvim)               machine)
```

| Piece | Where | What it does |
| --- | --- | --- |
| **agentd** | [`agentd/`](agentd) | A small Go server on each of your Linux machines. It runs Claude Code sessions in the background, finds the ones you start in a terminal, and serves them over HTTP behind a token. |
| **Handy** | this repo (SwiftUI) | The iPhone and iPad app. [App Store](https://handy.yashanand.dev/app) (coming soon). |
| **handy.nvim** | [yashanand1910/handy.nvim](https://github.com/yashanand1910/handy.nvim) | The same chats in a Neovim pane, usable on its own. |
| **Push relay** | [`agentd relay`](agentd/relay.go) | Sends notifications and Live Activities for the App Store app, at handyrelay.yashanand.dev. |

## Get started

On the machine where your agents run (Linux, with [Claude Code](https://claude.com/claude-code) logged in):

```sh
curl -fsSL https://handy.yashanand.dev/install | sh
```

That installs agentd, starts it as a service and installs Claude Code's hooks (in
`~/.claude/settings.json`). Then make it reachable from your phone over HTTPS
([Tailscale or a Cloudflare tunnel](docs/reach.md)) and pair with that `https://` URL:

```sh
agentd setup https://my-machine.example.ts.net
```

Scan the QR code it prints with your iPhone's Camera, and Handy opens on your sessions. The
full guide is at [handy.yashanand.dev/docs](https://handy.yashanand.dev/docs/).

Anything a machine is missing (tmux and handy.nvim for Jump in, the GitHub CLI for cloning, more machines)
shows up as a suggestion in the app and in `:checkhealth handy`, with the command that fixes it.

## Free

Handy is free, with no Handy account, ads or tracking. Everything is open
source: you can also build the app yourself with your own Apple developer account (see
[Building](docs/building.md)).

## Docs

- [Getting started](docs/README.md)
- [Reaching your machine from your phone](docs/reach.md)
- [Several machines](docs/machines.md)
- [Configuration](docs/configuration.md)
- [Notifications](docs/notifications.md)
- [Building the app yourself](docs/building.md)
- [agentd's API](agentd/README.md)
- [Privacy](docs/privacy.md)

## Contributing

Issues and pull requests are welcome. Before your first pull request is merged, the CLA bot
asks you to agree to the [Contributor License Agreement](CLA.md) with a comment.

- The app: `brew install xcodegen && xcodegen`, then open `Handy.xcodeproj`. Launch with
  `-demo list` (or `chat`, `new`, `settings`…) to see any screen on sample data, no machine
  needed.
- agentd: `cd agentd && go test ./...`; run a scratch one with `agentd -addr 127.0.0.1:7799`.

## License

[AGPL-3.0](LICENSE). The Handy name and icon are not covered: see [TRADEMARK.md](TRADEMARK.md).
