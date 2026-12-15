# Handy — Dev · App Store gallery

[Listing copy](listing.json) · [iPhone originals](screenshots/APP_IPHONE_67) · [iPad originals](screenshots/APP_IPAD_PRO_3GEN_129)

## iPhone

<p>
  <img src="screenshots/APP_IPHONE_67/01-list.jpg" width="24%" alt="Home">
  <img src="screenshots/APP_IPHONE_67/02-lock.jpg" width="24%" alt="Lock Screen">
  <img src="screenshots/APP_IPHONE_67/03-chat.jpg" width="24%" alt="Chat">
  <img src="screenshots/APP_IPHONE_67/04-island.jpg" width="24%" alt="Dynamic Island">
  <img src="screenshots/APP_IPHONE_67/05-asks.jpg" width="24%" alt="Quick replies">
  <img src="screenshots/APP_IPHONE_67/06-new.jpg" width="24%" alt="New sessions">
  <img src="screenshots/APP_IPHONE_67/07-usage.jpg" width="24%" alt="Usage">
  <img src="screenshots/APP_IPHONE_67/08-machineinfo.jpg" width="24%" alt="Machine details">
</p>

## iPad

<p>
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/01-split.jpg" width="32%" alt="Sessions and chat">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/02-lock.jpg" width="32%" alt="Lock Screen">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/03-chat.jpg" width="32%" alt="Chat">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/04-asks.jpg" width="24%" alt="Quick replies">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/05-new.jpg" width="24%" alt="New sessions">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/06-usage.jpg" width="24%" alt="Usage">
  <img src="screenshots/APP_IPAD_PRO_3GEN_129/07-machineinfo.jpg" width="24%" alt="Machine details">
</p>

The Lock Screen and Dynamic Island crops come from [ActivityKit capture 49496046934](https://github.com/yashanand1910/handy/actions/runs/49496046934). The in-app screens use [text-only samples](https://github.com/yashanand1910/handy/actions/runs/49498494704). The system views are crops of the simulator, not a rendering of an Island inside the app.

## Refreshing the gallery

1. Run the `store` workflow with `steps=capture`. This builds a simulator-only copy with sample data and starts a local ActivityKit activity. No APNs credentials or App Store upload are involved.
2. Download both `captures-*` artifacts into a fresh directory. Check the Lock Screen and both Island states for unrelated notifications, permission dialogs and unexpected crops.
3. Use Pillow 13 and the [Inter variable font](https://github.com/google/fonts/tree/main/ofl/inter) (optical size, weight). Run `python3 -I store/capture/layout.py <captures-directory> <path-to-Inter.ttf> <empty-output-directory>`. Review the results at full size. Adjust the crops if iOS changed the layout.
4. Replace the reviewed files in `store/screenshots/`, preserving order and device sizes. The `screenshots` step uses only those files. Use `status` to check processing. Neither step submits for review.
