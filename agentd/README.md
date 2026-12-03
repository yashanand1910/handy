# agentd

Serves this machine's Claude sessions to [Handy](https://github.com/yashanand1910/handy), the
iPhone/iPad app, and drives its Live Activity. Sessions are Claude Code chats in avante, in
nvim, in tmux.

- **Finding sessions:** Claude Code hooks (`agentd hook`, installed into
  `~/.claude/settings.json`) report every session, however it was started, plus running
  `claude` processes started with `--session-id` or `--resume`. Walking up from each process
  gives its nvim (RPC socket) and its tmux pane.
- **Status:** avante over nvim RPC when the session is in nvim, else the hooks (prompt, tool
  use, permission request, stop), else the transcript.
- **Messages, title and progress:** read from the transcript,
  `~/.claude/projects/*/<id>.jsonl`. Progress comes from the todo list.
- **Replies:** to the avante chat (nvim), pasted into the tmux pane (terminal `claude`), or,
  for a closed session, a background `claude -p --resume`. A reply sent mid-turn is held
  until the turn ends.
- **Notifications:** when a session finishes or needs you, an alert you can reply to.
- **New sessions:** start a chat in an nvim already open in the repo. If none is, agentd
  opens one in the repo's tmux window, or in a new window of the busiest session.
- **Live Activity:** started over APNs when a session gets busy, updated as it goes, and
  ended once every session is idle.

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
agentd lists all machines from the Cloudflare tunnels named `handy-*`. For "Jump in", create a Shortcut named `Handy <name>` with Rootshell's "Open Connection Profile"
action for that machine, and set Command to the Shortcut Input.

## API

All endpoints need `Authorization: Bearer <token>`.

| Endpoint | Does |
| --- | --- |
| `GET /state` | `{host, sessions, windows, repos}`; each session lists its `queued` replies |
| `GET /events[?session=id]` | Server-sent events: `state` on every change, and `messages` for that session |
| `GET /machines` | `[{name, url, online}]` for every `handy-*` tunnel |
| `GET /sessions/{id}/messages` | `[{id, role, text}]`, where role is `user`, `assistant` or `tool` |
| `POST /send {"ID", "Prompt"}` | Reply to a session. `{"queued": true}` if it's mid-turn: sent when the turn ends |
| `POST /unqueue {"ID", "Prompt"}` | Drop a queued reply |
| `POST /stop {"ID"}` | Interrupt the session's turn |
| `POST /close {"ID"}` | End a running session; replying later resumes it |
| `GET /history[?cwd=]` | Recent sessions, running or not, in one project or all |
| `GET /releases` | Handy's GitHub releases (`v1.0.<build>`), newest first |
| `POST /hook` | Claude Code hook events, from `agentd hook` |
| `POST /seen` | The app was opened: finished sessions leave the Live Activity |
| `POST /new {"Repo", "Prompt"}` | Start a session in a repo under `~/code` |
| `POST /push {"Kind": "device", "start" or "update", "Token", "Label"}` | The app's notification and Live Activity push tokens |
