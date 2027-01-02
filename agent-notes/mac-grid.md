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

## MAC-9: tile size, length of a video, count

* `GridZoomModel(defaults:)` keeps the size in `UserDefaults` under `grid.itemSize`. The
  grid controller owns the model (`controller.zoom`). RootView has to pass the store in.
* A video tile shows "0:12" beside the play symbol, VoiceOver says it too.
* `WindowedDataSource.countText`: "1 item", "1,200 items", "200+ items", same words as
  Windows. Windows also says "about 499 items" for a moment while an album loads again;
  left out here, as the Mac replaces the count with the first page.
* Found: `AssetInfoFormatter.videoDuration` ends the app for a length such as "inf" or
  "1e300" (seen in a test run). The grid checks before it calls it, the info panel does
  not. Told mac-viewer.

## Home and End (UX review 13)

* Home (Fn and the left arrow) scrolls to the top, End to the bottom. The selection stays,
  as in Finder. Windows moves the selection with these keys, each follows its system.
* `controller.perform(.scrollToTop)` can be used for a menu item.

## Date scrubber

* It can be dragged now, and its date follows at once (it asks the layout, the cells come
  later). It does not fade while it is dragged or under the mouse, and a hidden one lets
  clicks through to the photo.
* Fixed on the way: it ran upside down. At the top of the library it stood at the bottom,
  because AppKit puts floating views in a flipped container. Seen in a test window.
* Not tested: that the fade waits for the mouse (needs a real pointer).
* `DetailViewerKeyTests.plusAndMinusZoomThePhotoOnScreen` and
  `spaceClosesAPhotoButNotWhileItIsStillHeld` fail now and then in my copy, without any
  change of mine in `Detail/`. They passed in three full runs before. Told mac-viewer.

## Check mark on selected tiles (UX review 7)

* White check mark on an accent circle plus the ring, as in Recently Deleted. Looked at
  rendered tiles (white, black, accent colored and a 60 point tile) in light and dark: the
  mark can be read on all of them. VoiceOver says "selected" from the label of the tile.
* At the smallest tile size the length of a video over an hour is cut off ("1:...").
