# Checking a change and reporting back

## Before you check

- Rebuild and relaunch the app the way the project normally does, and wait until its window is showing.
- `inspect_element` and `find_elements` read the app selected in Loupe. If they say no app is selected, or nothing is at the note's spot, call `get_status` and ask the person to select the relaunched app in Loupe's toolbar.
- The element has to be visible. A note about a sheet, popover, or menu needs that part of the app open. Loupe never clicks, so you can't open it yourself: ask the person to open it, or check the code instead and say in your message that you couldn't see it on screen.

## What to check

- `inspect_element` with the note's `number` finds the note's element where it is now, even if your change moved it, and reads it. Compare it with what the note asked for: a new title, value, role, or size (`frame`).
- For a note about several elements, `inspect_element` returns `elements`, each with `found`. Check every one, not only the first. Requests such as "make these the same size" are about how they compare, so compare them with each other.
- Loupe recognizes the element by its identifier, name or text. If your change renamed or removed it, `inspect_element` says Loupe can't find it and gives where it was last seen. Use `find_elements` with the new label to check it. The note's badge stays faded at that spot until the element turns up again (with several elements, only when none of them can be found), and the element's `onScreenNow` shows `"found": false`.
- If `find_elements` says `"searchedWholeApp": false`, or the element sits in a long list that may need scrolling, an empty result doesn't mean the element is gone. Look closer with `inspect_element`, or ask the person to bring it into view.
- Some visual changes (color, font weight, spacing) don't show up in what Loupe reads. Check what you can, such as the frame for size and spacing, and tell the person what to look at.

## Writing the message

Messages appear in a small window on the note's badge. One or two plain sentences: what changed, where, and anything to try. Skip code blocks, lists, and long explanations.

- Done: "Renamed the button to Export in `ExportToolbar.swift`."
- Done, with something to try: "Made the sidebar 40 points wider in `SidebarView.swift`. Try it with a long project name."
- Dismissed: "Left this as it is. The close button is drawn by macOS, not by this app."
- Partly done (leave the note open): "Bolded the title in `HeaderView.swift`. The subtitle color comes from the system theme, so I haven't changed it yet. Should it always be gray?"
