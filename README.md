<p align="center">
  <img src="branding/icon.png" width="112" alt="Handy icon">
</p>

<h1 align="center">Handy</h1>

<p align="center"><b>Your coding agents, in your pocket.</b><br>
Watch your Claude Code sessions, answer them and start new ones, on any of your machines, from your iPhone, iPad or Neovim.</p>

<p align="center">
  <a href="https://handy.yashanand.dev/app">App Store (coming soon)</a> ·
  <a href="https://handy.yashanand.dev">Website</a> ·
  <a href="https://handy.yashanand.dev/docs/">Docs</a> ·
  <a href="https://github.com/yashanand1910/handy.nvim">handy.nvim</a>
</p>

<p align="center">
  <img src="docs/images/list.png" width="23%" alt="Sessions">
  <img src="docs/images/chat.png" width="23%" alt="A chat">
  <img src="docs/images/asks.png" width="23%" alt="Answering a question">
  <img src="docs/images/new.png" width="23%" alt="New session">
</p>

## What it is

Coding agents run for minutes at a time and then stop to ask you something. Handy lets you
keep them moving from wherever you are:

- **Every session on every machine** in one list, live: what each one is doing, its to-do
  progress, and which ones need you.
- **Chat** with any session: replies stream in as they're written; answer permission
  prompts and questions with a tap; send photos.
- **Notifications and a Live Activity** when a session finishes or needs you, with replies
  right from the notification. Press and hold the Dynamic Island to see the request on
  supported iPhones.
- **Start sessions** in any repo on any machine. Handy can clone the repo from GitHub
  for you, and you can switch models and effort mid-chat.
- **Usage and limits** for your plans, on Home and on the Lock Screen.
- **Jump in** to a session's terminal when you want the full view. It needs tmux, Neovim
  with handy.nvim (sessions started from the app open in it), Rootshell and a Shortcut the
  app walks you through.

<p align="center">
  <img src="docs/images/activity.png" width="46%" alt="A Live Activity with two sessions working and one waiting for approval">
  <img src="docs/images/island.png" width="46%" alt="Compact and expanded views of the same request in the Dynamic Island">
</p>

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
