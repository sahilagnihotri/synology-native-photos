# windows-screens

Screens for albums and favorites in the Windows app.

- `AlbumDialog.cs` asks for an album or a name. `PhotoActions` runs every change through one method, so `IsBusy`, the message and the sign out rule are in one place. It returns true when a list may have changed, also after a failure.
- The grid toolbar and the viewer got one small "..." button ("Albums and favorites"), so they fit in the smallest window (800 wide). The context menus offer the same.
- In the dialog, typing a name lets the chosen album go, and choosing an album empties the name. So it is always clear where the photos go.
- UI Automation can open a context menu with `IUIAutomationElement3.ShowContextMenu`. The .NET classes lack it, so `test-ui.ps1` calls the COM function by its place in `UIAutomationClient.h`. No mouse, no keyboard, no focus.
- An album or Favorites with more than 200 photos shows "201 items" until the user scrolls: the NAS gives no total, see `GrowsWhilePaging`. Tests can only check the count of small albums. The album tile has the real count.
- Adding a photo that is in the album already still says "1 item added". The text comes from the shared `Collections`.
- Not tested in the real window: a failed change, the error state of the dialog, and a sign out while the dialog is open. The made up library never fails these calls. `Collections` has unit tests for failure and sign out.
- Falsified with 18 deliberate faults, one at a time: the UI test failed for each of them. They were: a new album without its photos, adding none to an existing album, no removal, no reload after a removal, a favorite that is never removed, deleting without a question, deleting after Cancel, no reload after a delete, delete and remove offered for shared and smart albums, these albums in the dialog, actions for the shared space in the grid and in the viewer, "Add to Favorites" in the viewer of Favorites, an album and a name at once (both ways), an OK button that is always on, and a toolbar too wide for the smallest window.
- The control run without a fault failed once: the menu of the viewer was gone before the test used it. The cause is not proven. The likely one is the focus, which the viewer takes when it opens and another program can take too. `Open-More` now opens a menu up to three times. Three full runs after that passed without a second try.
- Checks that were not falsified on their own: Cancel in "New Album", an empty new album, and the items in the context menu of the grid.

## Fixes after the review

- Ctrl+A in a list without a total loads to its end first (`PhotoGrid.SelectAll`). A click, Escape, another list or an action on the selected photos ends the wait. No other control selects all photos. Shift+End still goes only to the end that is known so far.
- `PhotoActions` starts every delete and change through `Start` and ends it through `End`. `AlbumsChanged` and `FavoritesChanged` say what changed, and the main window compares that with what it shows. A list that lost photos loads again at once. One that got photos waits until nothing is selected and the viewer is closed.
- `ShowWorking` shows a message that stays until the next one. A refused action replaces it, so after that the progress is no longer visible, but the result still is.
- The check of the recycle bin before the question about a delete, and loading many selected photos before the album dialog, show no progress.
- The made up library reads files in its cache folder: `hold-pages`, `fail-pages`, `hold-changes`, `new-photo`. The UI test makes them, to be slow or away like a real NAS. The Linux app compiles the same file.
- `Send-Key` in `test-ui.ps1` gives keys to the input window of the app with `SendMessage`, and sets Control only in the key state of the app's own thread. Nothing goes through the keyboard. The grid must have the focus, which it gets when the viewer closes.
- The other way round is still possible: one run failed because the search box held "imi" before the text of the test. The test never types that. The likely cause is somebody typing while the test window was in front. Not proven.

Branches and the check in `test-ui.ps1` that reaches them:

| Branch | Check |
| --- | --- |
| Select all: a total, a growing list | "Select all": 20,000 and 500 of 500 |
| Select all ended by a click, Escape, leaving the page | "Select all", loop over the three |
| Select all, end not found, then found again | "Select all" with `fail-pages` |
| `TellIfBusy`: busy, dialog open, free | Delete during a change, Delete behind the dialog, all other steps |
| Turn of a signed out account | the guest opens the album dialog during the change of the last user |
| `End`: same account, other account | all changes, the guest sees no message |
| `Finished` with a sync waiting | 20,001 items after the change |
| `AlbumsChanged`: known id, no id, photos added, photos removed | "Filling" opened during the change |
| `FavoritesChanged`: added, removed | Favorites opened during the change |
| Albums page during a change | "Filling, 3 items" |
| Progress texts, longer than 12 s | each text except "Creating the album..." |
| Viewer: Close, Escape, Next, Delete, Edit, menu while busy | loop over the actions |
| Ctrl+Z while busy | after the album dialog |
| Opening a photo while busy | while a photo leaves Favorites |

Not reached: "Creating the album..." (the made up NAS answers at once), a list that got photos while some are selected or the viewer is open, `EndWorking` when no result follows, and an action that starts while select all still loads.

Falsified with 20 faults, one at a time, with the UI test failing at the check for that branch: 5 for select all (old selection, click ignored, Escape ignored, no message, selecting without the end) and 15 for the changes (one flag for all accounts, no `Finished`, no reload of the open album or of Favorites, no id ignored, the old comparison of lists for both, albums page not told, no progress, progress gone after 12 s, silent when busy in the grid, in the viewer by button and by key, for Ctrl+Z and for opening a photo, talking over a dialog). Two of these needed a second look: opening a photo in silence passed at first, because the message of Ctrl+Z was still there, so that check moved. "No reload" of the album and of Favorites already fail in the older steps.

Under heavy load the test stopped three times just after it opened a context menu. The cause is not proven, but Windows closes a menu when the focus moves. `Use-Menu` now tries up to three times, like `Open-More`. Three runs after that passed without a second try.
