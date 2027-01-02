# final-review-mac

Fixes from the last review of the Mac app before 1.1.0.

## Decodes are shared (finding 3)

- Each step of the zoom slider asked for the full size, and only downloads were
  shared. Measured with a photo of 24 megapixels: one request took about 260 MB,
  six at once made six decodes and took about 1.4 GB.
- `OriginalImageCache` now shares a decode that runs, by photo and size. It is a
  task of its own, so a cancelled request does not end it. A failed one is not
  remembered. After Clear Cache or a sign out an old decode is not stored and
  nobody new joins it, but after Clear Cache the photo on screen still gets it.
- Tests: `requestsForOneSizeShareADecode`, `aFailedDecodeIsNotRemembered`,
  `aDecodeFromBeforeClearCacheIsNotUsedAgain`. Each seen failing without its part.

## Space held down (finding 4)

- Space closed the photo, and its key repeat then opened it again from the grid.
- Test: `aHeldSpaceDoesNotOpenThePhotoAgain`, seen failing.

## Shift click after a change of the list (finding 6)

- The anchor was a place in the old list. `PhotoSelectionModel.reset()` forgets it,
  `clear()` keeps it for Escape.
- OPEN: `PhotoGridController.clearSelection()` has to call `selection.reset()`
  instead of `selection.clear()`. Until then the fix has no effect. All its callers
  change the list. Tried in a build copy together with a test of the controller:
  the grid suites passed.
- Test of the model: `aShiftClickInAnotherListStartsThere`, seen failing.

## Not done

- A drag does not check the size of the cached file (finding 5), see MAC-29.
- Retry in the viewer uses a damaged cached file again. It would need an
  `expectedSize` in `displayImage`, with the same open question as MAC-28.
