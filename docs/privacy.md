# Privacy

Handy connects to agentd on your own Linux machines. You don't need a Handy account.

- **Sessions.** The app sends messages and files to agentd over HTTPS. Handy doesn't host
  your chat history. Your coding agent, model provider and any connected tools process
  requests according to their own settings and policies.
- **Pairings.** The app stores pairing tokens in the device keychain and syncs them
  through iCloud Keychain, end-to-end encrypted by Apple. A pairing for a `handy-<name>`
  tunnel also covers sibling machine tunnels on the same domain.
- **Notifications and Live Activities.** Your agentd stores push registrations locally.
  Unless you configure direct delivery, it sends the device or activity token, Apple's
  signed app transaction and the push content to `handyrelay.yashanand.dev` through
  Cloudflare. The relay verifies the transaction and forwards the push to Apple. The
  relay application doesn't save these requests or log their contents.
  Notifications can include a machine URL, project name, session identifier, title and
  message preview. Live Activities can show session titles, recent steps, progress,
  and machine operation details. You can manage notifications and Live Activities in iOS Settings.
- **Link previews and icons.** Your machine fetches previews and site icons for chat links.
- **No analytics, tracking or ads.** Handy includes no third-party analytics or advertising SDKs.

Questions? [Open an issue](https://github.com/yashanand1910/handy/issues) without posting
private messages, tokens or pairing codes.

Last updated 2026-12-15.
