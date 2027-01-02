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

## RR-4: a large sync made Select All smaller

* After Select All the photos that were never loaded are known by id only. A reload in place
  looked only for the loaded ones, so one that a large sync had moved further than the pages
  read anyway counted as gone. The selection shrank without a word.
* The reload now gets those ids too. Only a photo that was looked for in the whole list and not
  found counts as gone.
* It starts over when ids become known during its last read, or when a photo moves between
  being found and its page being read.

## RR-5: Select All could take a photo that nobody saw

* After Select All a place that was never loaded is only a number. A sync can put another photo
  there with the same count and days, and a delete then took that one.
* The list now keeps `client.indexWatch.mark` from before it was counted. If the index is being
  written, or was written since, a place without a known photo is refused and the ids of the
  rest are not read. Photos with a known id still work. So do lists with fixed photos.
* A new count after a write starts the list over, as it would hide that the places changed.
* The price: during a long sync, Select All and then Delete is refused, unless every row was
  loaded. Nothing is deleted then.
* The watch sees only writes that go through the client of this app. The core has no other.
* One of 10 full runs failed in a test whose name was lost in the output. The other nine passed
  with the same code.

## MAC-27: the same gap in albums and searches. DEFER(MAC-27)

* They are read live from the NAS, so the watch cannot see a change. A Shift range or Select All
  over rows that were never loaded takes what the NAS returns there later.
* Refusing every place without a known photo would be safe, but then Select All in an album
  works only after scrolling through all of it. That needs the rows to be read first, which is
  more than a few lines.

## FR-1: a drag after Select All left photos out

* AppKit leaves a photo without a file promise out of the drag and says nothing. After Select All
  in a large library only the loaded photos reached the folder.
* A drag now starts only when every dragged photo is loaded. If not, `onDragRefused` is called.
  RootView has to show `PhotoGridController.dragRefusedMessage` as a notice. Asking loads no pages.
* Not checked: when AppKit asks. A drag with made up mouse events never reached
  `canDragItemsAt`, and the header does not say. Check by hand that a plain click on a photo after
  Select All shows no notice, and that one drag shows one.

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

## Pinch to zoom (UX review)

* A pinch on the trackpad resizes the tiles from 60 to 320 points, through the same
  `controller.zoom` as the slider, so the size is remembered as well. The photo under the
  fingers stays where it is. Between two photos, the top one on screen stays.
* Steps under 2 points are left out, as each new size lays out the whole list again.
* The slider follows once mac-session commits the hookups in RootView (`controller.zoom`,
  `countText`, `onSelectionLost`). They were in the working tree when this was written.
* Tested with a made up gesture. A real trackpad was not used.

## Times at 100,000 photos

Debug build, fake core, load of the Mac about 32:

* One pinch step 21 to 36 ms, one slider step 18 to 19 ms: over one frame at 60 Hz. The
  cause is the number of days, not of photos, see MAC-25 below.
* One step of the scrubber 3 to 6 ms, following the top photo 15 ms.
* Select All 141 ms and its highlight 290 ms, on the main thread, once per Select All.
* The ids of all photos are known after 2.4 s, in the background. A reload that keeps such
  a selection takes 2.76 s in all. The time with the real core was not measured.

## MAC-25: a faster layout for the zoom, measured and not done. DEFER(MAC-25)

Measured in a small program of its own with empty tiles, 100,000 photos, 1400 by 900 points,
optimized build. One zoom step with its scroll, median:

| Days with photos | Flow layout (now) | Layout of our own | Compositional layout |
|---|---|---|---|
| 1 | 3 ms | 4 ms | 2 ms |
| 2,500 | 13 to 15 ms | 3 ms | 178 ms |
| 5,000 | 40 ms | not measured | not measured |
| 8,000 | 92 to 101 ms | 2 ms | 1,202 ms |

* The time grows faster than the number of days and hardly with the number of photos. A debug
  build is as slow, as the time is spent inside AppKit. A fixed header size, headers that are
  not pinned and an invalidation that keeps the header sizes do not help.
* A layout of our own had the same tile frames (about 184,000 compared, none different), but
  did not behave the same. AppKit keeps the pinned headers of its own layouts in a floating
  container, and gives VoiceOver one list per day. With our own layout the headers lie in the
  scrolled view and those lists come out different. Both would have to be built again, and
  checked with a real trackpad and with VoiceOver, which was not possible here.
* The compositional layout has both, but is far slower and slows down scrolling as well
  (89 ms for 40 points at 2,500 days). It also rounds the frames of tiles.
* Only a zoom is slow, scrolling is under 1 ms. Worth another look when a real library has
  more than about 3,000 days with photos.
