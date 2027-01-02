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
- Waits for `mac-session`: `RootView` still uses the old init of
  `SaveCopyController`, which goes when that is switched.
- For the core: the name of its file has no space in it (`download_original`), so
  a personal and a shared photo with equal unit id and cache key would share it.
  The cache makes those two wait for each other. Adding the space is cleaner.
