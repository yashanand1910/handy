# agentd

Serves this machine's Claude sessions to [Handy](https://github.com/yashanand1910/handy), the
iPhone/iPad app, and drives its Live Activity. It runs Claude Code sessions itself (hosted
sessions), and also finds `claude` run in a terminal.

- **Hosted sessions** (`host.go`): each runs in its own `agentd host <id>` process, which
  owns `claude -p` in stream-json mode (the Agent SDK's protocol, run in an interactive zsh
  for `env.zsh`) and serves `~/.local/state/agentd/hosts/<id>.sock`. Hosts start with
  `setsid`, so restarting agentd leaves them running, and no window owns them: handy.nvim
  (`.config/nvim/lua/handy`) and the app are both clients. Replies, Stop, permission
  answers, model switches and Close go to the host; the reply being written streams to
  watchers as `live` events. Log: `hosts/<id>.log`.

- **Finding sessions:** Claude Code hooks (`agentd hook`, installed into
  `~/.claude/settings.json`) report every session, however it was started, plus running
  `claude` processes started with `--session-id` or `--resume`. Walking up from each process
  gives its tmux pane.
- **Status:** from the host for hosted sessions, else the hooks (prompt, tool use,
  permission request, stop), else the transcript.
- **Messages, title and progress:** read from the transcript,
  `~/.claude/projects/*/<id>.jsonl`. Progress comes from the todo list.
- **Replies:** to the session's host, or pasted into the tmux pane (terminal `claude`). A
  closed session is resumed in a new host; one still running under an editor (an old avante
  chat) gets its replies once it exits. A reply sent mid-turn is held until the turn ends.
- **Notifications:** when a session finishes or needs you, an alert you can reply to.
- **New sessions:** hosted. The app's Jump in lands in the nvim showing the session, else
  opens nvim on it (`:Handy open <id>`) in a new tmux window.
- **Closing** a session ends its host (or its `claude` process); replying resumes it.
- **Machines:** spawns dev machines on EC2 (any region, on-demand, with the type and disk you pick)
  and runs `scripts/bootstrap` on them over SSH until their agentd answers; terminates them
  after running `scripts/nuke` on them. Each machine can also update itself (`./update`: dotfiles, tools,
  agentd) or publish the dev images (`./publish`). Only instances tagged `handy=<name>` can be
  terminated, never the machine doing it. Each spawn or terminate is its own process
  (`agentd op <id>`, it outlives agentd restarts) with its own Live Activity. AWS
  credentials come from `env.zsh`; new machines get the `yash-master` key pair
  (`~/.ssh/master`) and a `handy-ssh` security group, created per region where missing.
- **Live Activity:** started over APNs when a session gets busy, updated as it goes (counts and statuses at once, a step's
  words at most every 10 seconds: each push wakes the phone), and ended once every session is idle. Each iPhone and
  iPad has its own, tracked apart.

It listens on `127.0.0.1:7787` behind a bearer token. cloudflared publishes it at
`https://handy-<name>.yashanand.dev`.

## Setup

`scripts/install.sh agentd`, which `scripts/bootstrap <name>` runs for you. It:

- builds agentd into `~/.local/bin`
- creates or reuses the tunnel `handy-<name>` and its DNS record
- runs both as services: systemd user units, or OpenRC on beam

Files:

| Path | What | Shared via the private image |
| --- | --- | --- |
| `~/.config/agentd/token` | Bearer token, the same on every machine | yes |
| `~/.config/agentd/apns.p8`, `apns.env` | APNs auth key, plus `APNS_KEY_ID=` and `APNS_TEAM_ID=` | yes |
| `~/.cloudflared/cert.pem` | Cloudflare login for yashanand.dev, used to create tunnels | yes |
| `~/.config/agentd/name` | This machine's name in the app | no |
| `~/.cloudflared/<id>.json`, `handy.yml` | This machine's tunnel | no |
| `~/.local/state/agentd/push.json` | Push tokens the app registered | no |

Without the APNs files everything works except the Live Activity. Logs:
`journalctl --user -u agentd -u handy-tunnel` (OpenRC: `/var/log/agentd.log`).

The app needs no setup: the token is built into it (CI secret `AGENTD_TOKEN`), and every
agentd lists all machines from the Cloudflare tunnels named `handy-*`. For "Jump in", create one Shortcut named `Handy`: Get Dictionary from Input, Rootshell's
"Find Connection Profiles" where Name is the dictionary's `profile`, then "Open Connection Profile"
with that profile and Command set to the dictionary's `command`. Each machine needs a Rootshell
profile named like it; the app sends `{"profile": <name>, "command": "tmux attach …"}`.

## API

All endpoints need `Authorization: Bearer <token>`.

| Endpoint | Does |
| --- | --- |
| `GET /state` | `{host, sessions, windows, repos, ops, config, clones}`; each session lists its `queued` replies, `since` (when what it's doing now began, for elapsed times) and `links` (the Linear tickets, GitHub PRs, issues and runs, and marshal integrations it's about, in that order of sites, each site's main one first: the branch's, then one the title names, then live before finished, yours before Claude's, newest first. Found from what you wrote (links, ids like `CED-2654`, `repo#N`, `PR #N`), what its commands act on (gh pr/issue writes and the links `create` prints, commit messages, branches it creates or pushes, Linear API calls), its title's ticket, and its branch's ticket and PR; never from Claude's own words, which name tickets as examples); `blocked` when a plan's limit ended its turn (`{kind, plan, window, message, model, at, resetsAt, autoResume}`: Claude's 5-hour or weekly limit with its reset from the plan's limits, ChatGPT's limit or OpenRouter's credit with no reset; replies are held until the reset, then it continues by itself unless auto-resume is off; switching to another plan's model clears it); each op lists `times` (when each step began). `config` is the dotfiles against origin: `{behind, ahead, changed, unapplied}` (unapplied: pulled since `./update` last ran) |
| `GET /sessions/{id}/edits[?scope=session]` | What the session's last turn that changed files (or the whole session) changed: `{prompt, at, files: [{path, before, now, problem?}]}`. `before` is the file now with the turn's edit patches undone (`null`: it created the file); `problem` says why a file can't be undone exactly. handy.nvim's review (`<leader>ar`) |
| `GET /events[?session=id[&after=msg][&pane=%N]]` | Server-sent events: `state` on every change, `load` (`{cpu, mem, disk, gpus}` in percent) when it has moved a few points, and for that session `messages` plus (hosted) `live` (`{"text"}`: the reply being written, `""` once it's in the messages). `pane`: the tmux pane of the nvim showing it, for Jump in |
| `GET /machines[?fresh]` | `[{name, url, online}]` for every `handy-*` tunnel (cached 30 s; `fresh` skips the cache) |
| `GET /sessions/{id}/messages` | `[{id, role, text, at}]`, where role is `user`, `assistant`, `tool` or `error` (an API error Claude Code ended the turn with) and `at` is when it was written (a tool step: when it started) |
| `POST /send {"ID", "Prompt"}` | Reply to a session. `{"queued": true}` if it's mid-turn: sent when the turn ends |
| `POST /upload` (JPEG body) | Saves a photo to `~/.local/state/agentd/uploads/`; `{"path"}` goes in the message for Claude to read |
| `GET /uploads/{name}` | A photo `/upload` saved (the app's thumbnails in the chat) |
| `POST /unqueue {"ID", "Prompt"}` | Drop a queued reply |
| `POST /stop {"ID"}` | Interrupt the session's turn |
| `POST /close {"ID"}` | End a running session; replying later resumes it |
| `GET /history[?cwd=]` | Recent sessions, running or not, in one project or all |
| `GET /releases` | Handy's GitHub releases (`v1.0.<build>`), newest first |
| `POST /hook` | Claude Code hook events, from `agentd hook` |
| `POST /seen` | The app was opened: finished sessions leave the Live Activity |
| `POST /new {"Repo", "Prompt", "Model"?}` | Start a hosted session in a directory under `~` or `/tmp`, optionally on a model from `/catalog`; returns `{"id"}` once the prompt is in |
| `GET /sessions/{id}/asks` | Tap-to-answer choices for the session's last message, when it asks something: each question with the line of the message that asks it, and whether it's only an offer (from Haiku; kept per message in `asks.json`) |
| `POST /permit {"ID", "Option"}` | Answer the session's permission prompt with one of its `permit` choices |
| `GET /models` | The models a new session can use (live from a running chat, else the last seen) |
| `GET /usage` | Claude's plan limits, this machine's tokens by day, model and project, and `plans`: ChatGPT (tokens this week, `limited` since a request was refused for the plan's limit; OpenAI reports nothing else) and OpenRouter (credit `balance`, `credits`, this week's `spent`) |
| `POST /effort {"ID", "Effort"}` | Sets a hosted session's effort (`low`, `medium`, `high`, `xhigh`, `max`) from its next request: Claude Code's effort, which the gateway passes to other labs as reasoning effort. `/state` reports it as `effort` |
| `POST /autoresume {"ID", "On"}` | Whether a blocked session continues by itself (`"Continue."`, or the replies you queued) once its limit resets; on by default. Only for blocks agentd saw before their reset |
| `POST /model {"ID", "Model"}` | Switches a hosted session to another model (any `id` of `/catalog`), from its next turn. Its `modelId` in `/state` is the model it is on |
| `GET /catalog` | Every model a session can run through the model gateway, with public benchmark scores: `{models, benches, alerts, updated}`. A model's `id` is what Claude Code runs (`claude-opus-5-5`, `openrouter/<lab>/<model>`), `plan` how it's paid (`claude` or `openrouter`), `scores` by bench key, `variants` the effort a score was measured at. Sources: OpenRouter's model list (which models exist and can use tools), Artificial Analysis (Intelligence, speed; `ARTIFICIAL_ANALYSIS_API_KEY` in `env.zsh`), Terminal-Bench 2.0 and LMArena. Refreshed every 6 h; the list also goes into Claude Code's model picker (`modelPicker` in `~/.claude/settings.json`). A model new since the last refresh that ranks top 10 on Intelligence, Terminal-Bench or Agent Arena joins `alerts` and is announced by notification (`kind: model`), from the online machine whose name sorts first |
| `POST /catalog/dismiss {"ID"}` | Takes a model off `alerts` |
| `GET /chatgpt` | This machine's ChatGPT sign-in: `{signedIn, email, models, clientID, idToken}` (the models the plan offers; the registration and identity other machines sign in with) |
| `POST /chatgpt/login` | Starts a sign-in with ChatGPT (OpenAI's Sign in with ChatGPT for self-hosted apps): `{url}` to open in a browser on a device that serves the callback on `127.0.0.1:1455` (Handy does while it shows the sign-in). The first sign-in registers the app "Handy"; with `{"ClientID", "IDToken", "Email"}` from another machine's `/chatgpt`, a machine signs in with that registration and account, which ChatGPT doesn't ask you to approve again (one registration serves every machine; each keeps its own host id and tokens) |
| `POST /chatgpt/callback {"URL"}` | Finishes it with the URL the browser was sent back to; tokens go to `~/.config/agentd/chatgpt.json` and are refreshed hourly. Returns the new `/chatgpt` |
| `POST /chatgpt/logout` | Signs this machine out (revokes the refresh token) |
| `/chatgpt/v1/...` | OpenAI's API with this machine's ChatGPT token, for the gateway's `chatgpt/<model>` route: Responses requests go out unstored and streamed, without the fields the plan refuses; a caller that didn't ask for a stream gets the completed response |
| `POST /push {"Kind": "device", "start", "update", "ended" or "op", "Token", "Label", "Device"}` | The app's notification and Live Activity push tokens (`op`: Label is the op id). Device (the app's identifierForVendor) keeps each device's Live Activity apart |
| `GET /github-repos` | `[{name, description, private, pushed, path}]`: every repo `gh` can clone, newest push first (cached 10 min); `path` is where it clones to |
| `POST /clone {"Repo"}` | Start cloning `owner/name` into `~/code/name` (your own) or `~/code/owner/name`; it's in `/state`'s `clones` until it shows in `repos` (or with its `error`) |
| `GET /regions` | AWS regions a machine can be spawned in |
| `GET /instance-types?region=` | `[{type, category (cpu/gpu), vcpu, mem, gpus, gpu, gpuMem, arch, price}]`, cheapest first |
| `GET /instances` | `[{name, id, region, type, state, launched}]`: every instance tagged `handy=<name>` |
| `POST /spawn {"Name", "Region", "Type", "Disk"}` | Start spawning a machine; returns `{"id"}` of the op. Progress is in `/state`'s `ops` |
| `POST /terminate {"Name"}` | Start nuking and terminating another machine; returns `{"id"}` |
| `POST /update {"Kind": "machine" or "image"}` | On this machine: `machine` runs `./update` (pull, install steps, then agentd); `image` runs `./publish` (push, the same, then both images; stops on uncommitted changes). Returns `{"id"}` |
| `POST /dismiss {"ID"}` | Drop a finished op |
| `GET /info` | This machine: `{cpus, cpuModel, mem, gpus: [{name, mem}], disk, diskFree, os, kernel, arch, uptime, ip, ec2}` (`ip`: its public address); `ec2` is `{id, type, region, zone, price, launched}` on EC2, else null |
| `GET /link?url=` | `{kind, title, state, tone, detail}` for a link in a chat: a GitHub PR (checks, review), issue or Actions run via `gh`, a Linear ticket (`LINEAR_API_KEY` from `env.zsh`), or a marshal integration (its `Integration` status on the group's PRs). `kind` is `""` for any other link. Cached a minute |
| `GET /favicon?host=` | A site's icon, fetched here (public addresses only) and kept in `~/.local/state/agentd/favicons/`, so the phone never contacts the site |
| `GET /ping` | 204, for the app's latency |
