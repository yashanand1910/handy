# Privacy

Handy is built so that your code and conversations stay between your devices and your
machines.

- **Your sessions** (messages, code, files) travel only between the app and the agentd
  servers you pair, over HTTPS. Nobody else, including the developer, receives them.
- **Tokens** you pair are kept in your device's keychain and synced through iCloud Keychain,
  end-to-end encrypted by Apple. They are sent only to the machines you paired.
- **Notifications** to the App Store app pass through Handy's push relay
  (handy.yashanand.dev), which forwards them to Apple's push service. A notification holds a
  session's title and a short preview of its latest message. The relay checks your
  subscription receipt, does not store notifications, receipts or device tokens, and keeps no
  logs of their content.
- **Purchases** are handled by Apple. The developer sees only Apple's anonymous sales
  reports.
- **No analytics, no tracking, no ads.** The app has no third-party SDKs.
- **Link previews and site icons** in chats are fetched by your own machine, never by the
  phone.

Questions: open an issue at https://github.com/yashanand1910/handy/issues.

Last updated 2026-12-15.
