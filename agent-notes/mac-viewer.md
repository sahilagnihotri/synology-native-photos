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
