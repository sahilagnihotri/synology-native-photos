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
