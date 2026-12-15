# Notifications

When a session finishes or needs you, agentd sends an alert you can reply to from the
notification, and keeps a Live Activity on the Lock Screen while sessions work.

## With the App Store app

Pushes to the App Store app go through Handy's relay at `handy.yashanand.dev`, which holds
the app's push key. The app hands agentd your subscription's signed receipt when it
registers for notifications; agentd sends it along with each push and the relay checks it
with Apple's signature. The relay keeps nothing: it forwards the push to Apple and forgets it.

Nothing to set up: subscribe in the app and allow notifications.

## Building the app yourself

Use your own APNs key: put the `.p8` in `~/.config/agentd/apns.p8` and

```sh
# ~/.config/agentd/apns.env
APNS_KEY_ID=ABC123DEFG
APNS_TEAM_ID=XYZ987TEAM
APNS_TOPIC=com.example.handy
```

With a key, agentd talks to Apple directly and never uses the relay.
