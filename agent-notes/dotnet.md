# dotnet

Windows and Linux apps. The WinUI app cannot be compiled on this machine: every change in
`MySynologyPhotos.App` mirrors code that compiled and passed in the Linux app, and is uncompiled.

## MAC-23: an undo takes the turn

- `Undo()` in both `PhotoActions.cs` takes the turn of the other changes and shows
  "Restoring..." until it ends. A refused undo takes nothing, so it works after the change.
- No deadlock: the turn is never waited for, and the turn inside `DeleteModel` is another one.
- Linux screen tests, all 115 pass, none skipped. Seen failing: with the old `Undo()`, with the turn
  taken out (3 cases), and with turns that outlive a sign out (the test about the next user).

## MAC-24: an open map marker after a delete without an answer

- After every sync that ends, both apps ask the library which photos of the open marker are gone
  (`MapModel.GoneAsync`, shared). Nothing vanishes when the library cannot be read or its first
  import is not complete, nor under a selection or the open viewer: then it waits, as the grid does.
- It runs after every sync and not only after such a delete: `SyncAsync` can return a sync that
  started before the delete, and then only the next one knows.
- "Gone" is measured as on the Mac, with the photos that have a place. A photo that lost only its
  place on the NAS also leaves the open marker. It stays in the library.
- A delete that took nothing now clears the selection in a marker too, as it always did in the
  library. Otherwise the selected photos themselves would keep the list from being loaded again.
- Tests: 3 shared cases (Debug and Release, 200 pass) and 3 screen cases (118 pass), none skipped.
  Each seen failing against its own mutation: 8 mutations, 8 caught.
- Test trap: `rsync -a` brings a file back with its old time, so MSBuild keeps the build of a
  mutation. Touch the sources after a restore.

## TEST-2: signing out, on Linux

- New: a sign out while the save window for one photo is open. Nothing is written, asked for or
  told, and without the sign out the same steps save the file. The one for a folder existed.
- A delete and a copy whose photos load now check that no further page is asked for after a sign
  out. "Add to album" had that check already.
- Seen failing: without the account checks in `SaveCopiesAsync`, and without the generation check
  in `PhotoSource.ResolveAsync`.
- Cannot be tested here: the same on Windows. `SaveCopiesAsync` of that app uses the Windows App
  SDK pickers directly, so it needs a Windows PC, and a picker that a test can replace, as
  `MainWindow.Pickers` is on Linux. Taking the focus from an open menu there needs Windows too.
