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

## Trap: a test that failed only in the full run was an old build

- After a mutation run the work volume still held a changed `MySynologyPhotos.Core.dll`. `rsync -a`
  puts the old file times back, so MSBuild sees no newer source and keeps the changed build, although
  the sources are equal. Delete `build/linux/dotnet` in the volume after every mutation run.
- The app and the test were right: with that folder deleted, all 120 screen tests passed.

## Critical read of DeleteModel, PhotoActions and OriginalsStore

Fixed, each with a test that fails without the fix:
- A photo that was deleted and then restored from Recently Deleted under the same id stayed hidden in
  its map marker until the next sign out. The list of hidden ids is now emptied when the map opens,
  because the map reads the library then. Not known: whether a real NAS keeps the id.
- A sign out while a drag makes its copies: the drag still got an answer, or the next user an error
  message. On Windows the files are asked for only at the drop, so old ids could be loaded with the
  session of the next user. That Windows part is not compiled and has no test.
- "Open in default app": a copy that failed left its folder, perhaps with a part of the photo.

Found by reading only, not fixed and not reproduced:
- (Both findings about "Save a copy" that stood here are fixed, see "Copies that the user keeps".)
- An undo that fails halfway reports no restored ids, so a photo that is back stays hidden in the
  open marker until the map is opened again.
- After a delete without an answer, `SyncAsync` can return a sync that began before the delete. What
  is gone then leaves the grid only with the next sync.
- The title of a marker keeps its old number of photos after some left. The status line is right.

No fault found: the account checks between the parts of a delete, a late undo or bin list of another
account, a download that ends after a sign out.

## Review finding in efa330d: a photo that one sync missed

- Confirmed. The way over the map was already right since d97596a. A marker that comes back from under
  a search still left the photo out, because the id was remembered.
- Ids that a sync misses are no longer remembered. Every marker asks the library when it is shown, so
  a photo that is gone can be seen there for a moment until the answer comes.
- Seen failing: ids remembered (search), no question when shown (two cases of the delete without an
  answer), and without the fix of d97596a (map).
- Still so: a marker that stays open does not get the photo back by itself, only when it is opened again.

## RR-3: covered, now tested for both ways to the map

- The sidebar and "Back" both end in `Navigate("Map")`, which empties `_gone`. No change of the app was needed.
- There are two guards. Without the clear, both ways fail for a photo the user deleted and restored.
  For a photo that a sync missed, both ways fail only when the ids of a sync are remembered as well.
- An answer about gone photos that comes late can put nothing back: since c8f1333 it is not stored.

## Copies that the user keeps

- `SafeCopy` in the shared Core writes `.<random>.part` in the same folder, flushes it to the disk and
  only then moves it to its real name. A failure removes that file and no other one.
- An empty file takes the real name just before the move, because `File.Move` without replacing looks
  first and then renames on Linux, and two copies can fall into that gap. A kill between those two
  steps leaves an empty file with the real name. A kill earlier leaves the `.part` file. Nothing cleans up either.
- A file is replaced only when it was there as the save window closed. One that appears during the
  download stays, and the copy becomes "name (2)". The message shows the real path.
- The old file stays whole until the new one is complete. On Linux it keeps its rights, and a link stays a link.
- Seen failing: partial file kept, written under the real name, name only looked at, old file written
  over, link replaced, replacing unasked (Core and screen), never replacing.
- Not tested: a real full disk or kill (a stream that fails stands in for it), and a move that fails
  after the name was taken. The calls in the Windows app are not compiled.
