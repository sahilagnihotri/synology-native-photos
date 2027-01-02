# mac-files

## MAC-20: Clear Cache during a load

- Cause: the button called the same `clear()` as a sign out, which ends every
  download and decode with `CancellationError`. `clear(keepingWhatLoads: true)`
  now lets them finish and leaves a file that is being read.
- Tests: `clearCacheLetsADownloadFinish`, `clearCacheLeavesAFileInUse`, both seen
  failing without the fix.
- Left: a video gets a path and opens it a moment later. Clear Cache in exactly
  that moment still removes the file. Try Again helps.

## MAC-12: Save a Copy and the file of the core

- The Mac cache and the core use the SAME folder, `<cache_dir>/originals`: the
  core writes `syno-orig-<16 hex>`, the cache `<hash>.<extension>`.
- `OriginalImageCache` now moves the file of the core instead of copying it, and
  one download at a time writes it. Save a Copy asks the cache, as the viewer,
  the editor and drags do, so nobody takes a file from another.
- A download only for a copy is evicted first (`isPassing`), so saving many
  photos does not push out what the user looked at.
- A download that began under another sign in is thrown away, and a decoded image
  is not shown after one (needs the `account:` argument in `RootView`).
- After a cancel the late download stays in the cache, within its limit.
- `RootView` uses it since 3fac004; the old init of `SaveCopyController` is gone.
- For the core: the name of its file has no space in it (`download_original`), so
  a personal and a shared photo with equal unit id and cache key would share it.
  The cache makes those two wait for each other. Adding the space is cleaner.

## MAC-11: Save a Copy uses what the viewer has

- `OriginalKey.of(asset, in: space)` is the key: space, unit id, cache key. The
  account needs no place in it: sign out and an account switch empty the folder.
- A cached file is used only if its size is the one the NAS reports. Otherwise it
  is downloaded again, so a cut off file is never saved. When the NAS reports no
  size, the file is trusted: files get their name in one step, when complete.
- The viewer, the editor, videos and drags pass the same key.
- Not checked: whether the reported size of a Live Photo is that of the still or
  of both files. If it is of both, such a photo is downloaded again each time.

## MAC-9: settings

- Theme (macOS setting, light, dark), the note on the trusted device and the
  license button, worded as on Windows. The checkbox is "Remember me" here.
- The theme applies at once when picked. Applying it at launch needs one line in
  `MySynologyPhotosApp.swift` (`mac-session`): `CacheSettingsStore().theme.apply()`.
- The license button shows only if the bundle has
  `licenses/ThirdPartyNotices.txt`, which every build has since 3ab2218.
- Not checked: how the taller settings window looks, as the app was not launched.

## R4-7: what the originals folder may grow to

- Nothing in the core limits `originals`: only a take over by the Mac cache, a
  sign out or an account change removes its `syno-orig-` files.
- Now each launch of the app brings the folder within the limit of the settings,
  oldest first, and removes `syno-orig-` files and cut off `.ingest-` copies
  older than an hour (a younger one may belong to a second copy of the app).
  Clear Cache removes those of any age. During a download it waits for its end.
- Removed are only regular files directly in that folder with a name the app
  makes. Folders, links and all other files stay and do not count. The core
  sweeps its own `.tmp-` files. No change in the core is needed.
- Oldest means the longest ago downloaded, not the longest ago looked at: the
  order of use is not kept across launches.
- The unit test host opened the REAL index and cache folders of the user. Early
  test runs of this change did so too, and did not change the real folder: its
  date is from July 2026. Since d723624 test runs use temporary folders.

## MAC-14: a cancelled step that the NAS is still working on

- `ActionStatus.finishing` counts cancelled steps without an answer. While
  nothing else runs, `ActionStatusView` says that the NAS is still finishing the
  last request, without Cancel. The turn is free, so the next action can start.
- A step that answered before the cancel does not count, and a sign out clears it.
- A download that ends after the cancel writes nothing to the chosen folder. It
  stays in the cache of originals, within the limit.
- Not checked: the message on screen, as the app was not launched.

## IndexWatch (for RR-5)

- `client.indexWatch.mark` is nil while a call writes the local index, else the
  number of writes that ended. The same number before and after means that pages
  read in between belong together.
- Counted, from reading the core: sign in, restore of a session, sign out,
  crawl, reconcile, delete, and restore from the recycle bin (it applies row
  removals that an earlier delete left). Not counted, because the core does not
  touch the index there: saving an edit, albums, favorites, emptying the bin.
- `AuthStateMachine` calls the core without the client, so the sign in of the app
  does not move the mark. It does change `sessionWatch.epoch` before it starts.
  Whoever compares marks across awaits compares the epoch too.
- A read of the grid can apply a removal that a delete during a sync queued. That
  happens only if the sync could not apply it at its end, which is rare.

## RR-6: a slow sign out and the next sign in

- While the NAS has not answered the sign out, it can refuse the old session.
  That shows the sign in form, so somebody else can be signed in when the wait
  ends. The steps after it then took their Keychain session, caches and phase
  (ACC-2). Quitting during the wait left the old session in the Keychain (ACC-1).
- `SignOutController` now advances `sessionWatch` first, and clears the Keychain
  and the caches before the wait. Afterwards it clears the caches again and
  resets the phase only if the epoch is still its own or the phase is `.expired`.
  A form that waits for a code, or shows a failed attempt, is left alone too.
- The core clears its own files before it waits, and accepts folders that are
  already gone, so wiping them first is safe (read in the code, not run).
- `RootView` did not have to change.
- `epoch` of `saveEditedPhoto` is required now, so that no caller can forget it.
