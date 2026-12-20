# Notifications

When a session finishes or needs you, agentd sends an alert you can reply to from the
notification, and keeps a Live Activity on the Lock Screen while sessions work.

On an iPhone with Dynamic Island, press and hold the activity to see which session needs
you. Tap to open Handy.

<p align="center">
  <img src="images/activity.png" width="46%" alt="A Live Activity with two sessions working and one waiting for approval">
  <img src="images/island.png" width="46%" alt="Compact and expanded views of the same request in the Dynamic Island">
</p>

## With the App Store app

Pushes to the App Store app go through Handy's relay at `handyrelay.yashanand.dev`, which holds
the app's push key. When the app registers for notifications it hands agentd the app
transaction Apple signed for your install; agentd sends it along with each push, and the
relay checks Apple's signature, so it only forwards pushes for the real app. The relay
stores no push content: it forwards the push to Apple. Apple's error statuses are logged
for 7 days.

Nothing to set up: allow notifications when the app asks.

## Building the app yourself

Use your own APNs key: put the `.p8` in `~/.config/agentd/apns.p8` and

```sh
# ~/.config/agentd/apns.env
APNS_KEY_ID=ABC123DEFG
APNS_TEAM_ID=XYZ987TEAM
APNS_TOPIC=com.example.handy
```

With a key, agentd talks to Apple directly and never uses the relay. Builds run from Xcode use
Apple's sandbox, so for those also set `APNS_HOST=api.sandbox.push.apple.com`.
