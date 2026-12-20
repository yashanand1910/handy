#!/bin/bash
set -euo pipefail
udid=$(xcrun simctl list devices available -j | jq -er --arg p "$1" '[.devices[][] | select(.name | test($p))] | last | .udid')
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b
xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged --batteryLevel 100 --cellularBars 4
mkdir -p captures
ui=(-project Handy.xcodeproj -scheme HandyUITests -destination "id=$udid" -derivedDataPath build-ui CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS=)
xcodebuild -quiet "${ui[@]}" build-for-testing
app=build-ui/Build/Products/Debug-iphonesimulator/Handy.app
if ! xcrun simctl install "$udid" "$app"; then
    # The notification extension isn't used when capturing Live Activities.
    mv "$app/PlugIns/HandyNotification.appex" "$RUNNER_TEMP/"
    codesign --force --sign - "$app"
    xcrun simctl install "$udid" "$app"
fi
for shot in list:light split:light chat:light asks:dark new:light machineinfo:dark usage:light activity:dark widget:dark models:light compare:light newmachine:light spawnactivity:dark; do
    xcrun simctl ui "$udid" appearance "${shot#*:}"
    xcrun simctl launch --terminate-running-process "$udid" dev.yashanand.handy -demo "${shot%%:*}"
    sleep 4
    xcrun simctl io "$udid" screenshot "captures/${shot%%:*}.png"
done
xcrun simctl ui "$udid" appearance light
TEST_RUNNER_SHOTS="$PWD/captures" xcodebuild -quiet "${ui[@]}" test-without-building \
    -only-testing:HandyUITests/ActivityShots -parallel-testing-enabled NO
