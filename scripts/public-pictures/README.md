# Retaking Loupe's public pictures

For `docs/loupe-note.jpg` (README) and `docs/social-preview.png` (the card for shared links).
Made on 26 December 2026 for Loupe 2.4.0. Use it again whenever the way Loupe looks changes.

## Steps
Everything it makes goes into `work/` beside these files, which git ignores.

1. `scripts/public-pictures/build.sh <Loupe checkout at the released tag>` builds the sample app, a backdrop, the helpers and a debug
   Loupe. The debug Loupe needs Accessibility permission once (System Settings, Privacy & Security).
2. `scripts/public-pictures/scenes.sh buttons rows writing` stages the scenes. It waits until nobody has used the Mac for 75 seconds,
   takes about 25 seconds a scene, and stops at once if someone uses the Mac. Pictures land in `work/shots/`. If other agents on the
   Mac use the debug Loupe too, set `LOCK` to a file they all check first.
3. `scripts/public-pictures/only_ours.py a-open b-open c-typed` checks that nothing but Loupe and the sample is in them. Look at them too.
4. From the top of the repository, `compose.py readme` and `compose.py card` make the two pictures:
   `scripts/public-pictures/compose.py readme scripts/public-pictures/work/shots/<name>.png <left,top,width> docs/loupe-note.jpg`
   `scripts/public-pictures/compose.py card scripts/public-pictures/work/shots/<name>.png <left,top,width> docs/social-preview.png`
   The card keeps everything outside its picture frame. Both need Python's Pillow.
5. Update the alt text and caption in `README.md`, and `og:image:alt` and `twitter:image:alt` in `docs/index.html`.

## How it stays honest and private
- Notes are made with real clicks and typing, and the agent's answers go through Agent Link. Only the time of day is changed (9:41).
- A plain window in the website's gradient stands behind the sample, so nothing of the desktop shows. A picture is only taken when no
  other window is in that area, and it's compared with one of only our own windows.
- Notes go to a scratch home folder. The debug Loupe's settings are saved first and put back after. The Loupe in Applications and its
  `--mcp` helpers are never touched, and only processes the script started are stopped, by process id.

## Things that caught us
- macOS resets its "seconds since last input" for simulated input too. To notice a real person, count hardware events
  (`CGEventSource.counterForEventType(.hidSystemState, …)`), which simulated input doesn't raise.
- A launch option can't carry the toolbar's saved place: macOS reads `{{x, y}, {w, h}}` as a list and ignores it. The script writes it
  to the debug app's settings instead.
- Simulated clicks go wherever they land, so the script checks whose window is there before each click, and that Loupe's note is open
  before typing.
- ScreenCaptureKit left out window shadows in every way we tried, even for the whole display. `screencapture` of one window had them, so
  the pictures now come from `screencapture`. That version hasn't been run yet: check that the shadows are there. The `-only` pictures
  used for comparing still come from ScreenCaptureKit, so they differ from the others where a shadow falls.
- `-NSRequiresAquaSystemAppearance YES` shows one app in the light look while the Mac stays dark.
- `CFFIXED_USER_HOME` moves an app's notes to another home folder, but not its settings.
