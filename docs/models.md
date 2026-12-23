# Other models

Claude works out of the box. Turn on the model gateway and the same chats can also run GPT
on your ChatGPT plan, or any model OpenRouter offers, with the same history, instructions
and memory:

```sh
agentd gateway on
```

It needs [uv](https://docs.astral.sh/uv/), or `python3` with `venv`. agentd installs a pinned
[LiteLLM](https://github.com/BerriAI/litellm) in `~/.local/share/gateway`, runs it as the
systemd user service `gateway` on `127.0.0.1:7788`, and points Claude Code at it in
`~/.claude/settings.json`, once it answers. If `ANTHROPIC_BASE_URL` there is already set to
something else, agentd leaves it alone. **Update** keeps the gateway current.

- **ChatGPT:** sign in from the app (**Sign in with ChatGPT**).
- **OpenRouter:** export `OPENROUTER_API_KEY` in your shell's setup, then run
  `agentd gateway on` again.

Claude models still go straight to Anthropic with your own login. Your Claude login is never
sent to another provider. Requests to other models, including the conversation, go to that
provider.

**Auto mode** on other models is checked by GPT through your ChatGPT plan, or Gemini Flash on
OpenRouter when that fails. With no verdict, the action is blocked or asks you.

`agentd gateway off` turns it off. Without systemd, keep `agentd gateway run` running and
then run `agentd gateway on`. Logs: `journalctl --user -u gateway`.
