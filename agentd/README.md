# agentd

agentd is what keeps your [Handy](https://handy.yashanand.dev) sessions going when you close
Neovim or walk away. It runs on each Linux machine where your coding agents work: it hosts
Claude Code sessions in the background, finds the `claude` you start in a terminal, and serves
them all, behind a token, to [handy.nvim](https://github.com/yashanand1910/handy.nvim) and to
the Handy app on your iPhone or iPad, which it also sends notifications and Live Activities.

Run it on several machines and they all work at once: every session shows up in one list, in
Neovim and on your phone, and Jump in takes you to any of them in tmux.

<p align="center">
  <img src="../docs/images/list.png" width="29%" alt="Live sessions grouped by project">
  <img src="../docs/images/machine.png" width="29%" alt="Machine status and resource usage">
  <img src="../docs/images/new.png" width="29%" alt="Choosing a repo and machine">
</p>

Install and pair: see [Getting started](../docs/README.md). In short:

```sh
curl -fsSL https://handy.yashanand.dev/install | sh   # agentd, its hooks and its service
agentd setup https://my-machine.example.ts.net         # prints a QR code to pair the app
```

## How it works

- **Hosted sessions** (`host.go`): each runs in its own `agentd host <id>` process, which
  owns `claude -p` in stream-json mode (the Agent SDK's protocol), run in your interactive
  login shell so it gets what your rc file exports, and serves
  `~/.local/state/agentd/hosts/<id>.sock`. Hosts start with `setsid`, so restarting agentd
  leaves them running, and no window owns them: handy.nvim and the app are both clients.
  Replies, Stop, permission answers, model switches and Close go to the host; the reply
  being written streams to watchers as `live` events. Log: `hosts/<id>.log`.
- **Finding sessions:** Claude Code hooks (`agentd hook`, installed into
  `~/.claude/settings.json` by `agentd setup` or `agentd install-hooks`) report every
  session, however it was started, plus running `claude` processes started with
  `--session-id` or `--resume`. Walking up from each process gives its tmux pane.
- **Status:** from the host for hosted sessions, else the hooks (prompt, tool use,
  permission request, stop), else the transcript.
- **Messages, title and progress:** read from the transcript,
  `~/.claude/projects/*/<id>.jsonl`. Progress comes from the todo list.
- **Replies:** to the session's host, or pasted into the tmux pane (terminal `claude`). A
  closed session is resumed in a new host. A reply sent mid-turn is held until the turn ends.
- **Notifications:** when a session finishes or needs you, an alert you can reply to.
- **New sessions:** hosted, in a repo from the list: git checkouts under `~/code` (one or
  two levels down) plus the repos where sessions and tmux windows already run. Clones go to
  `~/code`. The app's Jump in adds no tmux window for a folder that has one: it lands in the
  nvim showing the session, else opens the chat in an nvim there (`:Handy open <id>`), else
  runs nvim (`:Handy jump <id>`) in a zoomed pane of the folder's window, else in a new window.
  A pane or window it made closes with the session.
- **Closing** a session ends its host (or its `claude` process); replying resumes it.
- **Live Activity:** started over APNs when a session gets busy, updated as it goes (counts
  and statuses at once, a step's words at most every 10 seconds: each push wakes the phone),
  and ended once every session is idle. Each iPhone and iPad has its own.
- **Model gateway** (`gateway.go`, `agentd gateway on|off|run`): LiteLLM on 127.0.0.1:7788
  with [`gateway/config.yaml`](gateway/config.yaml) ([Other models](../docs/models.md)).
- **Optional features** (`settings.go`, off until set in `~/.config/agentd/config.json`, see
  [Configuration](../docs/configuration.md)): other machines from Cloudflare tunnels
  (`domain`), a dotfiles checkout's `./update` and `./publish` (`dotfiles`), and spawning and terminating
  EC2 machines (`spawn`: each spawn or terminate is its own `agentd op <id>` process, which
  outlives agentd restarts, with its own Live Activity; only instances tagged
  `handy=<name>` can be terminated, never the machine doing it). `/setup` tells the
  clients what's off and how to turn it on.
- **Keys** (AWS credentials, `LINEAR_API_KEY`, `ARTIFICIAL_ANALYSIS_API_KEY`,
  `OPENROUTER_API_KEY`): read from `~/.oh-my-zsh/custom/env.zsh` if it exists, otherwise
  from your login shell's environment. AWS also works with `~/.aws/credentials`.

It listens on `127.0.0.1:7787` behind a bearer token; publish it over HTTPS to reach it
from your phone ([Reaching your machine](../docs/reach.md)).

## Commands

| Command | Does |
| --- | --- |
| `agentd [-addr 127.0.0.1:7787]` | The server (what the service runs) |
| `agentd setup [url]` | Token, hooks and a systemd user service (restarted, so a rerun picks up a new binary; it also tries `loginctl enable-linger`), and prints the machine's name. With the `https://` URL your phone reaches, a QR code to pair the app, printed even if the service couldn't start |
| `agentd uninstall` | Removes the service and agentd's Claude Code hooks. Keeps `~/.config/agentd` and `~/.local/state/agentd` and says how to delete them |
| `agentd install-hooks` | Just the Claude Code hooks |
| `agentd relay [-addr :8080]` | Handy's push relay, not for your machines (see below) |
| `agentd hook`, `agentd host <id>`, `agentd op <id>` | Run by agentd and Claude Code themselves |

## Files

| Path | What |
| --- | --- |
| `~/.config/agentd/token` | The bearer token (`agentd setup` creates it); the same on all your machines if you want them to share pairings |
| `~/.config/agentd/name` | This machine's name in the app (default: the hostname) |
| `~/.config/agentd/config.json` | Optional features ([Configuration](../docs/configuration.md)) |
| `~/.config/agentd/apns.p8`, `apns.env` | Your own APNs key, for a build of the app you made yourself ([Notifications](../docs/notifications.md)) |
| `~/.local/state/agentd/push.json` | Push tokens the app registered |
| `~/.local/state/agentd/hosts/` | Hosted sessions' sockets and logs |
| `~/.claude/settings.json` | agentd's Claude Code hooks (`agentd setup` installs them) and `modelPicker`, which agentd keeps up to date: Claude models, plus others only with a model gateway (`ANTHROPIC_BASE_URL`) |

Logs: `journalctl --user -u agentd`.

## Push relay

The App Store app's push key can't be on your machine, so without `apns.p8` agentd sends
notifications through `agentd relay` at `https://handyrelay.yashanand.dev/push`. The relay
forwards a push only with the app transaction Apple signed for the install (the app hands
it to agentd when it registers for notifications), checked against Apple's root
certificate. It stores no push content; Apple's error statuses are logged for 7 days. It
runs on AWS Lambda behind Amazon CloudFront ([`ci/relay-lambda.sh`](../ci/relay-lambda.sh)
deploys it).

## Jump in

Jump in needs tmux, Neovim with [handy.nvim](https://github.com/yashanand1910/handy.nvim)
(sessions started from the app open in it), the Rootshell app and one Shortcut.

The app's Jump in opens a session's tmux pane in Rootshell, through one Shortcut named
`Handy`: Get Dictionary from Input, Rootshell's "Find Connection Profiles" where Name is the
dictionary's `profile`, then "Open Connection Profile" with that profile and Command set to
the dictionary's `command`. Each machine needs a Rootshell profile named like it; the app
sends `{"profile": <name>, "command": "tmux attach …"}`. The app walks you through it.

## API

All endpoints need `Authorization: Bearer <token>`.

| Endpoint | Does |
| --- | --- |
| `GET /state` | `{host, sessions, windows, repos, ops, config, clones}`; sessions are listed newest started first, a fixed order; each session lists its `queued` replies, `started` (its first message, which sets that order), `since` (when what it's doing now began, for elapsed times) and `links` (the Linear tickets, GitHub PRs, issues and runs it's about, in that order of sites, each site's main one first: the branch's, then one the title names, then live before finished, yours before Claude's, newest first; a PR in a marshal integration shows as the integration, and with any integration to show there are no GitHub links at all; less the ones you removed, which are in `unlinked`. Found from what you wrote (links, ids like `ENG-123`, `repo#N`, `PR #N`), what its commands act on (gh pr/issue writes and the links `create` prints, commit messages, branches it creates or pushes, Linear API calls), its title's ticket, and its branch's ticket and PR; never from Claude's own words, which name tickets as examples); `blocked` when a plan's limit ended its turn (`{kind, plan, window, message, model, at, resetsAt, autoResume}`: Claude's 5-hour or weekly limit with its reset from the plan's limits, ChatGPT's limit or OpenRouter's credit with no reset; replies are held until the reset, then it continues by itself unless auto-resume is off; switching to another plan's model clears it); each op lists `times` (when each step began). `config` is the `dotfiles` checkout against its remote: `{behind, ahead, changed, unapplied}` (unapplied: commits from other machines pulled since `./update` last ran; ones made on this machine are already live; absent without `dotfiles`) |
| `GET /sessions/{id}/edits[?scope=session]` | What the session's last turn that changed files (or the whole session) changed: `{prompt, at, files: [{path, before, now, problem?}]}`. `before` is the file now with the turn's edit patches undone (`null`: it created the file); `problem` says why a file can't be undone exactly. handy.nvim's review (`<leader>ar`) |
| `GET /events[?session=id[&after=msg][&pane=%N]]` | Server-sent events: `state` on every change, `load` (`{cpu, mem, disk, gpus}` in percent) when it has moved a few points, and for that session `messages` plus (hosted) `live` (`{"text"}`: the reply being written, `""` once it's in the messages). `pane`: the tmux pane of the nvim showing it, for Jump in |
| `GET /machines[?fresh]` | `[{name, url, online}]`: with `domain` set, every `handy-*` tunnel (cached 30 s; `fresh` skips the cache); otherwise just this machine, with `url` empty |
| `GET /setup` | `{features, suggestions}`: what's on here (`claude`, `login`: Claude Code signed in, `hooks`, `jump`: tmux and Neovim with handy.nvim, `push`, `machines`, `spawn`, `update`, `publish`, `gateway`, `github`) and, for what's off, `{id, title, detail, fix}` (`fix`: a command, or empty). `spawn` is suggested only when partly configured |
| `GET /sessions/{id}/messages` | `[{id, role, text, at}]`, where role is `user`, `assistant`, `tool` or `error` (an API error Claude Code ended the turn with) and `at` is when it was written (a tool step: when it started) |
| `POST /send {"ID", "Prompt"}` | Reply to a session. `{"queued": true}` if it's mid-turn: sent when the turn ends |
| `POST /upload` (JPEG body) | Saves a photo to `~/.local/state/agentd/uploads/`; `{"path"}` goes in the message for Claude to read |
| `GET /uploads/{name}` | A photo `/upload` saved (the app's thumbnails in the chat) |
| `POST /unqueue {"ID", "Prompt"}` | Drop a queued reply |
| `POST /unlink {"ID", "URL"}` | Stop tracking a link in a session, for good |
| `POST /draft {"Key", "Text", "At"}` | Keep what's typed and unsent, to continue on another device. `Key`: a session id, `new:<machine><repo path>` for a new chat, `answers:<session id>` for answers to its questions (JSON). `At`: when it was typed (unix ms, as a string); the newest wins, an empty `Text` clears. All of them arrive as `drafts` events (`{key: {text, at}}`) on `/events` |
| `POST /retry {"ID", "Prompt"}` | Resend a reply that failed to arrive (one of the session's `failed`) |
| `POST /stop {"ID"}` | Interrupt the session's turn |
| `POST /close {"ID"}` | End a running session; replying later resumes it |
| `GET /history[?cwd=]` | Recent sessions, running or not, in one project or all |
| `GET /releases` | Handy's GitHub releases (`v1.0.<build>`), newest first, from GitHub's public API |
| `POST /hook` | Claude Code hook events, from `agentd hook` |
| `POST /seen` | The app was opened: finished sessions leave the Live Activity |
| `POST /new {"Repo", "Prompt", "Model"?}` | Start a hosted session in a directory under `~` or `/tmp`, optionally on a model from `/catalog`; returns `{"id"}` once the prompt is in |
| `GET /sessions/{id}/asks` | Tap-to-answer choices for the session's last message, when it asks something: each question with the line of the message that asks it, and whether it's only an offer (from Haiku; kept per message in `asks.json`) |
| `POST /permit {"ID", "Option"}` | Answer the session's permission prompt with one of its `permit` choices |
| `GET /models` | The models a new session can use (live from a running chat, else the last seen) |
| `GET /usage` | Claude's plan limits, this machine's tokens by day, model and project, and `plans` with `today` and `tokens` (today and the last 7 days, UTC). ChatGPT reports `limited` when a request hit an app or plan limit, not a quota or reset. OpenRouter also has credit `balance`, `credits`, and this week's `spent`. |
| `POST /effort {"ID", "Effort"}` | Sets a hosted session's effort (`low`, `medium`, `high`, `xhigh`, `max`) from its next request: Claude Code's effort, which the gateway passes to other labs as reasoning effort. `/state` reports it as `effort` |
| `POST /autoresume {"ID", "On"}` | Whether a blocked session continues by itself (`"Continue."`, or the replies you queued) once its limit resets; on by default. Only for blocks agentd saw before their reset |
| `POST /model {"ID", "Model"}` | Switches a hosted session to another model (any `id` of `/catalog`), from its next turn. Its `modelId` in `/state` is the model it is on |
| `GET /catalog` | Every model a session can run through the model gateway, with public benchmark scores: `{models, benches, alerts, updated}`. A model's `id` is what Claude Code runs (`claude-opus-5-5`, `openrouter/<lab>/<model>`), `plan` how it's paid (`claude` or `openrouter`), `scores` by bench key, `variants` the effort a score was measured at. Sources: OpenRouter's model list (which models exist and can use tools), Artificial Analysis (Intelligence, speed; needs `ARTIFICIAL_ANALYSIS_API_KEY`), Terminal-Bench 2.0 and LMArena. Refreshed every 6 h; the list also goes into Claude Code's model picker (`modelPicker` in `~/.claude/settings.json`; only Claude models without a model gateway). A model new since the last refresh that ranks top 10 on Intelligence, Terminal-Bench or Agent Arena joins `alerts` and is announced by notification (`kind: model`), from the online machine whose name sorts first |
| `POST /catalog/dismiss {"ID"}` | Takes a model off `alerts` |
| `GET /chatgpt` | This machine's ChatGPT sign-in: `{signedIn, email, models, clientID, idToken}` (the models the plan offers; the registration and identity other machines sign in with) |
| `POST /chatgpt/login` | Starts a sign-in with ChatGPT (OpenAI's Sign in with ChatGPT for self-hosted apps): `{url}` to open in a browser on a device that serves the callback on `127.0.0.1:1455` (Handy does while it shows the sign-in). The first sign-in registers the app "Handy"; with `{"ClientID", "IDToken", "Email"}` from another machine's `/chatgpt`, a machine signs in with that registration and account, which ChatGPT doesn't ask you to approve again (one registration serves every machine; each keeps its own host id and tokens) |
| `POST /chatgpt/callback {"URL"}` | Finishes it with the URL the browser was sent back to; tokens go to `~/.config/agentd/chatgpt.json` and are refreshed hourly. Returns the new `/chatgpt` |
| `POST /chatgpt/logout` | Signs this machine out (revokes the refresh token) |
| `/chatgpt/v1/...` | OpenAI's API with this machine's ChatGPT token, for the gateway's `chatgpt/<model>` route: Responses requests go out unstored and streamed, without the fields the plan refuses; a caller that didn't ask for a stream gets the completed response |
| `POST /push {"Kind": "device", "start", "update", "ended" or "op", "Token", "Label", "Device", "Proof"?}` | The app's notification and Live Activity push tokens (`op`: Label is the op id). Device (the app's identifierForVendor) keeps each device's Live Activity apart; Proof is the app transaction the relay asks for |
| `GET /github-repos` | `[{name, description, private, pushed, path}]`: every repo `gh` can clone, newest push first (cached 10 min); `path` is where it clones to |
| `POST /clone {"Repo"}` | Start cloning `owner/name` into `~/code/name` (your own) or `~/code/owner/name`; it's in `/state`'s `clones` until it shows in `repos` (or with its `error`) |
| `GET /regions` | AWS regions a machine can be spawned in |
| `GET /instance-types?region=` | `[{type, category (cpu/gpu), vcpu, mem, gpus, gpu, gpuMem, arch, price}]`, cheapest first |
| `GET /instances` | `[{name, id, region, type, state, launched}]`: every instance tagged `handy=<name>` |
| `POST /spawn {"Name", "Region", "Type", "Disk"}` | Start spawning a machine; returns `{"id"}` of the op. Progress is in `/state`'s `ops` |
| `POST /terminate {"Name"}` | Start nuking and terminating another machine; returns `{"id"}` |
| `POST /update {"Kind": "machine" or "image"}` | `machine` updates Claude Code and agentd, then runs `dotfiles`' `./update` if any; `image` runs its `./publish`. Returns `{"id"}` |
| `POST /dismiss {"ID"}` | Drop a finished op |
| `GET /info` | This machine: `{cpus, cpuModel, mem, gpus: [{name, mem}], disk, diskFree, os, kernel, arch, uptime, ip, ec2}` (`ip`: its public address); `ec2` is `{id, type, region, zone, price, launched}` on EC2, else null |
| `GET /link?url=` | `{kind, title, state, tone, detail}` for a link in a chat: a GitHub PR (checks, review), issue or Actions run via `gh`, a marshal integration (Merged once its PRs are), or a Linear ticket (needs `LINEAR_API_KEY`). `kind` is `""` for any other link. Cached a minute |
| `GET /favicon?host=` | A site's icon, fetched here (public addresses only) and kept in `~/.local/state/agentd/favicons/`, so the phone never contacts the site |
| `GET /ping` | 204, for the app's latency |
