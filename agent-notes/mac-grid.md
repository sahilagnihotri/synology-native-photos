# mac-grid

## MAC-16: Select All over a Refresh

* After a Select All, or a Shift range into rows that are not loaded, the grid now reads
  the ids of the whole list, 1,000 at a time and away from the main thread. From then on
  each selected place has a known photo. A reload follows exactly those photos: a new one
  is not selected, one that is gone is left out.
* A delete compares every photo with its known id. Before, a photo that took the place of
  another one on the same day, after Select All and before the delete, was not noticed.
* When the ids are not certain (the index was ahead of the screen, the read failed, or the
  reload came first) the selection is cleared and `onSelectionLost` fires. RootView has to
  show it, asked of mac-session.
* Not tested: Shift click with the mouse, as a test cannot set `NSApp.currentEvent`
  (MAC-10). The same call after Shift and an arrow key is tested.
