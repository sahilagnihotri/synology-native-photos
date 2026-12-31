# linux-screens: albums and favorites in the Linux app

- A dialog that handles KeyDown for a text box stops the text: on X11 Avalonia writes the letter only when nobody took the key. The headless `KeyTextInput` does not show this, so a test looks at `KeyEventArgs.Handled`.
- A form for a dialog is a `Decorator`, not a `UserControl`. The content of a `UserControl` is in the window only after the next layout, so focusing it at once does nothing.
- Enter in a `ListBox` is taken by the list. The dialog listens to taken keys too, so that Enter chooses the album and adds.
- At the smallest window (800 wide) the toolbar with a selection had no room for the count, so the size slider hides there while photos are selected. Ctrl and + or the wheel still work.
- `scripts/linux/test-ui.sh` clicks "Save a copy" by its place, as the second item of the menu. New items go below it.
- A sync that ended while a delete or a change ran could leave its reload waiting until the next selection. `PhotoActions.Finished` starts it now.
- For whoever breaks code inside the Docker volume to falsify a test: rsync puts the old file back with its old date, and the build then keeps the broken program. Touch the sources before the next build.
- After photos leave an album with more than 200, the count can be too high until the last page loads again. `PhotoSource` works that way for every list without a total from the NAS.
- A lambda with a single `_` parameter makes `_` a real name, so `out _` inside it does not compile when the types differ.
- An action that opens a dialog from a menu first focuses the control the menu was about. Otherwise the dialog wants to give the keyboard back to the menu item, which is gone.
- `PhotoActions.AlbumsChanged` loads the albums page again, also when the change began on another page.
