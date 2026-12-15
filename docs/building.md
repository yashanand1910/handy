# Building the app yourself

You need a Mac with Xcode 26 and, for a device, an Apple developer account.

```sh
brew install xcodegen
git clone https://github.com/yashanand1910/handy && cd handy
DEVELOPMENT_TEAM=<your team id> xcodegen
open Handy.xcodeproj
```

Change the bundle identifiers in `project.yml` (`dev.yashanand.handy*`) to your own, and the
keychain group follows your team. Builds from Xcode and TestFlight don't ask for the
subscription. For notifications, set up your own APNs key ([Notifications](notifications.md)).

If you distribute your build, give it another name and icon ([TRADEMARK.md](https://github.com/yashanand1910/handy/blob/main/TRADEMARK.md))
and publish your source, as the AGPL requires.

## Demo mode

Launch with `-demo <screen>` to see any screen on sample data, offline: `list`, `chat`,
`busy`, `asks`, `new`, `newmachine`, `machineinfo`, `settings`, `welcome`, `activity`,
`widget`. CI's `screens` job screenshots them all in light and dark.
