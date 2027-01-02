# mac-files

## MAC-20: Clear Cache during a load

- Cause: the button called the same `clear()` as a sign out, which ends every
  download and decode with `CancellationError`. `clear(keepingWhatLoads: true)`
  now lets them finish and leaves a file that is being read.
- Tests: `clearCacheLetsADownloadFinish`, `clearCacheLeavesAFileInUse`, both seen
  failing without the fix.
- Left: a video gets a path and opens it a moment later. Clear Cache in exactly
  that moment still removes the file. Try Again helps.
