# dotnet

Windows and Linux apps. The WinUI app cannot be compiled on this machine: every change in
`MySynologyPhotos.App` mirrors code that compiled and passed in the Linux app, and is uncompiled.

## MAC-23: an undo takes the turn

- `Undo()` in both `PhotoActions.cs` takes the turn of the other changes and shows
  "Restoring..." until it ends. A refused undo takes nothing, so it works after the change.
- No deadlock: the turn is never waited for, and the turn inside `DeleteModel` is another one.
- Linux screen tests, all 115 pass, none skipped. Seen failing: with the old `Undo()`, with the turn
  taken out (3 cases), and with turns that outlive a sign out (the test about the next user).
