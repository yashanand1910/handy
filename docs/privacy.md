# Privacy

Handy connects to agentd on your own Linux machines. You don't need a Handy account.

- **Sessions.** The app sends messages and files to agentd over HTTPS. Handy doesn't host
  your chat history. Your coding agent, model provider and any connected tools process
  requests according to their own settings and policies.
- **Drafts.** What you type and haven't sent is saved on the session's machine, so your other
  devices can pick it up.
- **Pairings.** The app stores pairing tokens in the device keychain and syncs them
  through iCloud Keychain, end-to-end encrypted by Apple. A pairing for a `handy-<name>`
  tunnel also covers sibling machine tunnels on the same domain.
- **Notifications and Live Activities.** Your agentd stores push registrations locally.
  Unless you configure direct delivery, it sends the device or activity token, Apple's
  signed app transaction and the push content to `handyrelay.yashanand.dev`, through
  Amazon CloudFront to AWS Lambda. The relay verifies the transaction and forwards the
  push to Apple. It stores no push content; Apple's error statuses are logged for 7 days.
  Notifications can include a machine URL, project name, session identifier, title and
  message preview. Live Activities can show session titles, recent steps, progress,
  and machine operation details. You can manage notifications and Live Activities in iOS Settings.
- **Link previews and icons.** Your machine fetches previews and site icons for chat links.
- **Other models.** If you turn on the model gateway and pick another lab's model, your
  machine sends that conversation to OpenAI or OpenRouter, under their policies.
- **Public lists.** About every 6 hours your machine fetches public model and benchmark
  lists (OpenRouter, Artificial Analysis, Terminal-Bench, LMArena), and Handy's release
  list from GitHub. None of your data is sent.
- **No analytics, tracking or ads.** Handy includes no third-party analytics or advertising SDKs.

Questions? [Open an issue](https://github.com/yashanand1910/handy/issues) without posting
private messages, tokens or pairing codes.

Last updated 2026-12-26.
