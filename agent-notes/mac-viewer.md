# mac-viewer notes

## MAC-9, viewer keys and Retry for a video

- Compared with `ViewerPage.xaml.cs`. The Mac lacked + and - (now with and without
  Command), Space to play and pause a video, and the guard for a Space that is still
  held from opening the photo. All added.
- Left out on purpose: I without Command for the info panel. The Mac has Command I, in
  the menu too, and a test says that I alone does nothing.
- Space closes the viewer while a video loads or after it failed, as on Windows.
- A video has a Retry button and a spinner while it loads. Only the newest load touches
  the view, counted and not told apart by the id of the video, because a Retry has the
  same id.
- Not solved: when the file in the cache itself is broken, Retry reads the same file
  again. `OriginalImageCache` has no way to drop one file.
- Test harness: `ViewerHarness` in `DetailKeyActionTests.swift` puts the whole viewer in
  a window with photos from a temporary cache. Keys reach it only once `KeyCatcherView`
  is first responder, so `press` waits for that.

## Keys dead after opening a photo on a busy Mac (new, fixed)

- Found because the new window tests failed now and then. A trace of `KeyCatcherView`
  showed it: SwiftUI can run its only update before the view has a window, the request
  for the keys then goes nowhere, and nothing asked again. The window kept the keys, so
  arrows, Escape and Delete did nothing. It now asks again when it gets its window.
- Measured: three runs of up to 25 rounds failed at a load above 30 before, none after.
- A first test that only put the finished viewer into a window later did NOT show the
  bug (SwiftUI updates again then), so it was replaced by one on the view itself.
- `AVPlayer.rate` is 1 before the file is found good or bad. A video test has to wait
  for `readyToPlay`.

## Crop shapes (UX review 17, presets)

- Free, Original, Square, 4:3, 3:2, 16:9, 3:4, 2:3, 9:16 in the editor's header. The
  shape turns with the photo: 3:2 becomes 2:3, around the same pixels.
- Sizes are right to half a pixel a side. Over 8192 pixels on the long side the shape is
  computed on the smaller picture on screen, so a square can be off by one pixel there.
- No automated test clicks the menu itself: SwiftUI draws it without an `NSPopUpButton`.
  The model behind it and the frame on screen are tested.
- No straighten dial: not in this queue, still open from the review.

## Flip, same review item #17

- The flip comes after the turns and before the crop, so the crop stays in the space of what is on screen. In a mirror a turn to the right is a turn to the left of the stored photo, so `rotate` changes the sign.
- The exported file is checked block by block for all eight EXIF orientations, with every turn, flipped or not, and cropped.

## Odd data from the NAS

- `Int(_:)` of "inf" or "1e300" ends the app. The video length and frame rate are now hidden when they are impossible. The file size had the same trap above `Int64.max`.

## The viewer and the search field

- The viewer no longer takes the keys from a text that is being edited. Left open: while the search field keeps the focus, the viewer keys do nothing until the field lets go and the viewer updates again.

## One key for a cached original

- The viewer, the video player and the editor now find a cached original by `OriginalKey`, like the rest of the app. The thumbnail cache and the download itself keep the plain `cacheKey`.
- Shown by tests: a photo, a video and an editor whose original is in the cache under the new key download nothing.
