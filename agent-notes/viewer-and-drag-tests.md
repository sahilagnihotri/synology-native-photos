# Tests for the closed viewer (WIN-12) and dragging out (LNX-5)

## Closed viewer
- The fix is `!IsFree` after `EnsureAsync` in `Go` of `ViewerPage`, from `085a03f`
  on Windows. The Linux page has the same line.
- The Linux screen test holds back a page of the list (`SlowCore`), presses Right,
  closes the viewer and lets the page come. Without `!IsFree` it fails: the next
  photo is loaded behind the closed viewer. A video would play.
- The Windows page still has no test of its own. The logic is in the page, not in
  shared code. A seam: move the step into Core, for example
  `PhotoSource.StepAsync(index, step, generation, Func<bool> isFree)`, which gives
  the asset or null. Both pages then call it and one shared test covers both.

## Dragging out
- XDND works with xdotool. A GTK 3 window made with Python ctypes takes the drop,
  so no package is needed. No bug was found in the drag.
- The app was checked with openbox on X11 only. Wayland and a real desktop were
  not tried.

## Bug found, not fixed: Shift+F10 opens no menu on Linux
- The old window test passed without a menu: Down moved the selection in the grid
  and Return opened another photo. It now uses the menu key and looks for a menu.
- Cause: Avalonia's list of keys for the menu holds only `Apps` on X11. Printed
  from the running app.
- Adding Shift+F10 to `PlatformSettings.HotkeyConfiguration.OpenContextMenu` in
  `App.Initialize` works only when F10 is released before Shift, because Avalonia
  looks at the key going up. With Shift released first nothing opens. Handling
  Shift+F10 on key down in `PhotoGrid` and `ViewerPage` should cover both orders;
  that was not tried.
- `PhotoGrid.OnContext` says in its comment that Shift+F10 works.
