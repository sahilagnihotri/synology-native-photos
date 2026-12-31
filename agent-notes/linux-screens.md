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

## After the review of the album and favorite screens

- Enter in a `ListBox` selects the focused item first and bubbles after that. So a dialog compares its choice from before the key (a tunnel handler) with the one after it, and ignores a key that repeats.
- `Selection.Changed` also comes when a list starts again (`Reset`). That one handler ends the wait for the end of a list in every case where places changed.
- `GridLayout.Move` answers `End` with the first place when nothing had the keyboard before. A test clicks a photo first.
- After an album is opened with a click, nothing has the keyboard, so Ctrl+A does nothing until the user clicks in the grid or tabs to it. Not changed: `OpenFrom` also runs while the user types in the search box, and must not take the keyboard from it. Reported.
- `DeleteModel` lets one undo run at a time, also across a sign out (`_undoing`). An undo that hangs keeps `CanUndo` false for the next user. Shared code, reported.
- `ListBox.ContainerFromIndex` gives null between a new `ItemsSource` and the next layout. Seen with a probe that sets the source again and looks at once.

Which test covers which changed branch:

| Branch | Test |
|---|---|
| Enter: nothing chosen, just chosen, chosen before, held, from the name box | `Enter_in_the_list_never_adds...` |
| Ctrl+A, Shift+End: end unknown, known, empty list, list with a total | `Select_all_takes...`, `Shift_and_End...` |
| Wait for the end stopped by Escape, click, opening, another list | `Select_all_does_nothing...` |
| Wait stopped by Delete, a menu, an empty place, with photos selected | `What_starts_during_select_all...` |
| Two wishes, end not found | `The_last_of_two_wishes...`, `When_the_end_cannot_be_found...` |
| Turn free, taken, of a signed out account, ended late | `A_change_that_hangs...`, `A_delete_that_hangs...` |
| Running message for each kind, after the timer, closed, over | `A_change_shows...`, `A_message_of_a_running_change...` |
| Slow and quick checks before a question, held Delete | `What_is_loaded_before...`, `A_change_shows...` |
| A refusal while a question is open | `A_photo_that_loads_too_late...` |
| Refused in the grid, in the viewer (keys, buttons, menus), undo with and without something to undo | `What_cannot_start...` |
| Open album: outdated and idle, outdated with a selection, same list, no album | `An_album_opened_while...`, `The_open_list_is_loaded_again...` |
| Changed list: same account, signed out | `A_changed_list_is_told...` |
| `Finished` after a change | `A_sync_that_ends_during_a_change...` |

- A test that holds a `PhotoCell` can click another photo or nothing: the grid gives its cells new places when the list loads again, which happens just after a sync. `Screen.Click` looks the place up again after the frame. Without that, `Shared_photos_offer_neither...` failed in 5 of 6 runs on a busy machine, with it in 0 of 6.
