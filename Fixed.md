# Fixed — synology-native-photos

Completed work with commit hashes. Newest at top.

## Session 2027-01-02: the Mac app gets on par with Windows

- Mac fixes from the last reviews, each test seen failing (final run on `93fc419`: 856 and 6 XCTest
  passed, none skipped, normal and optimized, with the current core). Unsaved
  edits survive a lost session and come back for the same user only, MAC-19 (`1b4b53b`). An
  edited photo never goes to another account (`ae15038`). Flip in the editor (`72141a3`).
  Select All stays complete over a large sync (`034f339`). One decode per photo and size
  (`d9e3951`), a held Space does not reopen a photo (`2bd6ab0`), the viewer leaves the keys
  to the search field (`6d5ffce`), one cache key for originals everywhere (`e7d149d`).
- Signing out forgets the session at once, and a slow sign out leaves the caches of the next
  person alone, RR-6, ACC-1, ACC-2 (`174a5fb`, C# `0d2024d`). Saving an edit must name its
  sign in (`025e248`). Select All with a filter during a sync takes only what was on
  screen, RR-5 (`76763f2`).
- A Mac release holds no path of the build machine, REL-1: the core (`356bd3a`) and the debug
  entries of the app (`10dc8c9`). Seen in a clean Release build: 1.1.0 (2), macOS 26, no
  `get-task-allow`, three license files, no `/Users/` in any file.
- A drag to the Finder takes all selected photos or none, and says why, FR-1 (`6599850`,
  `0e5e687`, `93fc419`). A Shift click never starts from a photo of the list before, FR-6
  (`9b2f638`, `1318e75`). A cell test waits for the picture and not for a fixed time
  (`4504b6f`, `37096b9`).
- The Mac unit run hung now and then because a drag test showed a real alert (`c2fd140`).
- Mac files and settings (802 tests, each new one seen failing): Clear Cache does not end
  a load, MAC-20 (`201d7d8`). Save a Copy uses the cached original when it is the right
  and complete one, and takes no file away from others, MAC-11 and MAC-12 (`6969415`,
  `3fac004`). The originals stay within their limit across launches and Clear Cache
  removes them all, R4-7 (`7a78c8c`). Theme, licenses and the note about a trusted
  device (`b05de9d`, `9e200ad`). After a cancel the app says that the NAS is still
  finishing, MAC-14 (`cc3afda`); really stopping a request needs the core, MAC-35 in
  `TODO.md`.
- Mac release: version 1.1.0 (2), a Release build without the debug permission
  `get-task-allow`, and `dmg-from-app.sh` refuses an app that has it (seen on the app
  built before, which had it; v1.0.2 was not looked at).
- Windows and Linux: a saved copy gets its real name only when it is complete, and a file
  is replaced only when the user was asked about it (`29847d4`, shared tests 208, each
  new one seen failing). The Windows app itself was not compiled (MAC-22).
- Mac grid: the selection stays over a Refresh, MAC-16 (`a763ccd`; RR-4 and RR-5 in
  `tasks.md` are its open rest). Length on videos, count, tile size kept (`82fe347`,
  `f81dea2`). Home and End (`3929f62`), scrubber drag (`62c579a`), check mark on selected
  tiles (`46264a9`), pinch to zoom (`2fe452b`).
- Sign Out clears the local index, also offline, during a sync and after a crash, R4-10
  (`7f9288e`), and removes the downloaded files with it before it waits for the NAS, so
  a quit cannot leave them for the next person, RR-1 (`8f413e3`, found by the review
  with a failing test). A switch of account clears in the same way and overwrites the
  old rows, CORE-2 (`04ba1d0`). Workspace: 544 passed, 1 ignored (real NAS), in debug
  and release. 15 mutations tried on the last two, one led to a dead condition that is
  gone now.
- A photo that one sync missed is in its map marker again on Windows and Linux, RR-3
  (`c8f1333`, 124 screen tests).
- Mac: unit test runs open temporary folders and settings of their own (`d723624`).
  Before, the test host opened the real index and cache of the app.
- Windows and Linux: an undo takes the same turn as every other change, MAC-23
  (`abe019e`). An open map marker drops what the library no longer has, MAC-24
  (`efa330d`). Tests for a sign out while a save window is open or pages load, TEST-2
  (`7598780`; what needs a Windows PC is NET-4). Restored photos are on the map again,
  a drag ends with a sign out, a failed copy leaves no folder (`d97596a`). Full runs,
  nothing skipped: shared 201 and pieces 72 in Debug and Release, screens 122, window
  54 checks. The WinUI app is not compiled (MAC-22).
- Core: the tests of delete, restore, session and redirect check the exact request,
  R1-12 (`7044864`). A sync of 100,000 photos peaks at 14 MB instead of 135 MB, R3-8
  (`bfec4ba`); a side by side run of 1,600 random syncs gave the same rows as before.
- The Mac app carries the license texts of its 180 libraries (`3ab2218`).
- Small Mac items: own text when the Shared Space is off, MAC-18 (`2ffc54d`). A sign out
  tells when the session stays in the Keychain, MAC-8 (`d6e9df1`). Photos that cannot be
  loaded say so, with Try Again, MAC-7, and a map cluster shows what is left after a
  delete without an answer, MAC-15 (`46b571b`). The views themselves have no test (MAC-13).
- Undo from a recycle bin list with gaps, all three systems: MAC-5 (`5b160cf`).
  The core says when the list is not complete (too many files, a folder that is too
  deep or cannot be read, a count that does not fit), and then undo restores nothing.
  Windows and Linux delete in parts of 100, check the bin again after the question,
  and sync when the NAS did not answer. Found by the review and older than this work:
  a delete that waited for another one could run with the session of the next user.
  A gap that is gone a moment later does not use up the undo (`333860f`).
- Save a Copy on Windows and Linux knows rare formats: MAC-21 (`2930ad2`).
- Delete and undo: R5-3, R5-8, R5-10, R5-11 (`e8ed3a3`). A delete acts on exactly
  the photos that were selected or on none. Undo restores a file only when one
  entry fits by name and size. A review of that found more (`06f9be4`): deletes go
  in parts of 100 with progress, no answer from the NAS is not called a failure,
  the recycle bin is checked again after the question, files that were in the bin
  before are never restored, a full list of the bin restores nothing.
- Sync: R5-13, R5-14 (`c8ef669`, `06f9be4`). Selection and open photo are followed
  by id. Select All with photos that are not loaded is cleared, not shrunk.
- Sign in: R4-8, MAC-1, REV-F4 (`87bd543`).
- Accounts: filters, people, places and covers are gone for the next user, and a
  list that cannot be read says so (`405d296`). Also there: a cleared search inside
  a map cluster shows the cluster again, and the filter button shows what is
  applied, not what is only chosen. These two have no test, they are in the view.
- Editor: R4-9 (`d9b134c`), full size panoramas (`5a24cca`, `1324e1e`).
- The editor asks before Close, Quit, Sign Out or another sidebar row drops edits,
  and stays open during a save. A turn keeps the crop, the arrow keys move it
  (`73abb5d`, `95fcb41`, `5a51c29`).
- Dragging out never replaces a file, uses an original that is here already, says
  when it failed and never makes a file that macOS would run (`54a4e3a`, `5e3d91a`,
  `2798d17`, `32a2188`). Two opens of a video share one download (`25ddbdf`).
- R4-13, and the memory limit of the originals had no effect (`4975dbf`). R2-9 was
  fixed before: a video is looked up in that cache first.
- Albums, favorites and Save a Copy (ALB-1: `13bf023`, `9f29954`, `d86b1a0`,
  `0d26dff`), in the menu bar, the context menu and the toolbar. Left: MAC-11,
  MAC-12, MAC-14, ALB-4.
- Two reviews of the delete and album work, fixed in `122eb7c` and `f01c1f1`:
  Select All in an album or a search took only the loaded photos. An open photo
  behind the first page of a people filter closed at every sync. The question
  before a delete could stand over another photo. An unclear answer to a delete was
  called a failure. A delete closed a photo that was opened meanwhile. Found by a
  new test: right after a reload, Select All started at a page behind the new end.
- Recently Deleted reads again when it opens, and works with the keyboard
  (`d979e41`). People, places, subjects and tags past the first 500 (`b5a2dee`).
- Map: a failed load says so and keeps its pins, and it loads again after a sync
  without moving (`dd81c4c`). Syncs take turns, progress belongs to its space and
  account, and a failed refresh shows over the library (`b9b8f8b`). Before, a
  switch of the space during an import failed at once.
- WIN-4: the whole gate on the Mac. `scripts/ci/ci.sh all` passed for the format,
  clippy, Rust (515 tests) and the scripts. Its Swift stage cannot run in the agent
  sandbox (MAC-3), so the same tests ran with `xcodebuild test`: 723 passed, none
  skipped, in Debug and with the optimizer on, at `32a2188`. The Release app builds without a warning from the code. No UI tests.
- Every test run has Keychain entries of its own (`b881d41`). Before, a run hung
  for minutes in a sign in test.
- New tests were run against copies without the fixes and failed there, except:
  Command click (MAC-10), the addresses in `LoginHost`, and no upscaling and the
  pixel size in the editor (`d9b134c`).

## Session 2027-01-01: the small open items

- Core: CORE-3 a download over http whose end cannot be known is an error
  (`e43b218`); R1-12 in part, the mock tests check what is sent (`2c62856`); R3-9
  17 tests that could not fail are gone, and an empty list of photos to keep
  removes nothing from the index (`ed099b2`).
- Windows: ALB-6 progress with Cancel before a delete, Save a copy and the album
  dialog (`3e1d103`, `8094285`); ALB-3 the count of an album claims only what is
  known (`1b32284`); TEST-1 menus in the UI test (`feb3319`). Found on the way: a
  list opened after one that was scrolled down loaded all its pages (`50a5910`).
- Linux: ALB-5 the keyboard after opening an album (`b5a2eef`); TEST-1 albums and
  favorites in the window test (`6e87bad`); LNX-7 HEIC colours given as numbers,
  not HDR (`96a57ba`); LNX-8 Fedora without a HEVC decoder, run with real files
  (`bca69a1`); LNX-9 the pinned Rust in the image (`2f9a7b4`); ALB-3 (`d859e7e`);
  Cancel while photos load (`5cc0f47`, `f6797e7`). Found on the way: stretched
  videos (`6922ac2`), and no picture behind the message about a video that cannot
  be played (`08cae7b`).
- Both: a sign out while copies are saved ends it, and the next user sees no
  message of it (`ea23981`, `cdbf7cd`).
- REPO-1: the address of the NAS is a placeholder in every file (`660ae4b`). The
  history still has it. R6-3 and REV-F6: notes about old hashes and bundle ids
  (`05f73dd`). `TLDR.md` is new (`4784883`).
- Every new test was seen failing without its change. Without a test: the sign
  out during Save a copy on Windows (TEST-2), and on Linux the first of its two
  checks, which only repeats what `OriginalsStore` does.
- Gates, nothing failed or skipped except one core test that needs a real NAS:
  core 517 passed (fewer than before, see R3-9); Windows app 193 in Debug and in
  Release, UI test 411 checks, installer test; Linux shared 177 and pieces 72,
  both in Debug and in Release, screens 111, real window 54 checks; package test
  27 checks each on Ubuntu 22.04 and 24.04, Debian 12 and 13, 31 each on
  Fedora 44 and 45, lint 3. Nothing was built or run on a Mac (WIN-4).
- SHA-256, replaces the ones below:
  - `MySynologyPhotos-Setup-1.0.0.exe`
    `B57EAEB65C560030D25152980252F0F63F005DA0B7048981CD8F155B3E4428F8`
  - `mysynologyphotos_1.0.0_amd64.deb`
    `97d08fe426c04caa9ca8edb8ac21e0d2c686c71be829d7281df5415d45e650a9`
  - `mysynologyphotos-1.0.0-1.x86_64.rpm`
    `1f009751153781ac36536a6253d7d1b738e85247e5c853d04b183620885b8b30`

## Session 2026-12-31 to 2027-01-01: albums, favorites, Fedora package, core

- Albums and favorites in the Windows and Linux apps: make and delete albums, add
  and remove photos, mark favorites. Core and bindings `6c123bf`, Windows
  `7fdd396`, `6fb04e3`, `1e64594`, Linux `cc1ec6b`, `066ba4d`. Closes the
  `set_favorite` part of NAS-W2.
- Core (`d939b6c`): R2-7 reading works while a sync runs, AV-4 a busy sync no
  longer costs a sign in code, R2-9 (core part) downloads go straight to disk,
  CORE-1, CORE-2, MAC-2 and the comment part of REV-F6.
- `a8f4f27`: five defects that a review found in those: slow downloads and
  uploads ran into a time limit, an error page could be saved as a photo, and
  others. Also removes `.tmp-*` files of a crash (part of VC-5a).
- LNX-2 (rpm), LNX-7 (icon, man page): `a7b0e18`, `18b6314`, `d6878f5`, `fc1fa8e`.
- WIN-12 `d723218`, `75538a2` and LNX-5 (test on X11) `9cfaea6`. Found by that
  test: Shift+F10 opened no menu on Linux (`bf9aed0`).
- A second review, of the album and favorite screens, found eight defects:
  - Linux: a new album name, Tab and Enter put the photos into another album
    (`98abc9b`)
  - Ctrl+A in albums, Favorites and searches took only what was loaded
    (`b3e1ce6`, `037cee2`, `bc310b8`, Shift+End on Windows `2435b18`)
  - a change that hangs blocked the next user, no sign that a change runs, old
    lists after a change, a sync not shown, a message on the sign in page
    (`b3e1ce6`, `3488630`, `152831f`), the same for undo (`2435b18`)
  - an earlier step of the viewer could overtake a later one (`b3e1ce6`)
- Races in the Linux tests: `0e16dd3`, `4032c4f`, `d235408`.
- Every fix has a test that was seen failing without it. The fix for the last race
  (`d235408`) is the exception: one run failed before it, one passed after.
- Gates on `2435b18` with `d235408`, nothing failed or skipped except one core
  test that needs a real NAS: core 530 passed; Windows app 186 in Debug and in
  Release, UI test 296 checks, installer test; Linux shared 170 and pieces 58,
  both in Debug and in Release, screens 79, real window 28 checks; package test
  27 checks each on Ubuntu 22.04 and 24.04, Debian 12 and 13, 29 each on Fedora
  44 and 45, lint 3. No known holes in the libraries apart from WIN-14.
- SHA-256, replaces the ones below:
  - `MySynologyPhotos-Setup-1.0.0.exe`
    `C08168ECA74824E8E945DFE9157E4B12B77F6FEBF286D299A295C8BD24E0D8C1`
  - `mysynologyphotos_1.0.0_amd64.deb`
    `f2d33194735cc0efb5f190f71bfa215d892544187bd0a6c1d2e0ca5d6624aa97`
  - `mysynologyphotos-1.0.0-1.x86_64.rpm`
    `24282fffb1c80db3b56f65ce2346ecdee3a7093f1a298d3f7295d5d09b207b82`

## Session 2026-12-31: Linux app and developer guide

- LNX-1: the Linux app (Avalonia) with a `.deb` for Ubuntu 22.04 and later and
  Debian 12 and later. Core and shared C# on Linux `bb928b0`, screens `f77fd59`,
  keyring, pictures, editor and single instance `f366c14` to `6b46ceb`, package
  `965e5f4`, tests `62d6670` and `0fa431d`.
- An independent review found four things, all fixed with tests that fail
  without the fix. It found no way to lose an original.
  - a locked keyring kept the window from opening (`4bf20c3`, shared with
    Windows). Checked with the real app: the window opens after 1.6 s.
  - saved copies could only be read by the user, a number typed in Settings was
    not kept without Enter, and a click beside the sidebar reopened the page
    (`eec4a32`)
- `8d0c262`: a stream list disguised as a video could make the player open an
  address. Every video now gets the reader for its type.
- Developer guide in `documentation/developer/` with diagrams, files and classes,
  build and release: `4ae29ee`, `4f2d921`, `cd45f19`, `a29fb79`, `78ba0ce`.
- `419069a`: `scripts/shared/audit-deps.sh` covers the Linux app. Nothing known
  on either system apart from WIN-14.
- Gates on `419069a`, nothing failed or skipped: shared logic 140, Linux pieces
  58 (both in Debug and in Release), screens 30, real window 17 checks. Package
  test 22 checks each on Ubuntu 22.04 and 24.04, Debian 12 and 13, lint 3. It
  also installs and opens under WSL 2. SHA-256 of the package:
  `aa15eb1a069062bb12b7678500722673310edc23234668fb3b82ee0c0c39b7bc`.
- Windows on the same commit: `ci.ps1 all` passes (core 515 passed, 0 failed, 1
  ignored; app 156/0/0 in Debug and in Release; UI test 88 checks). New
  installer with the keyring fix, passed `test-installer.ps1`. SHA-256, replaces
  the ones below:
  `A23652F880FBC84FAEAA7B02E18241A24EAB5455F71EB2B7E50F3E37C2007876`.

## Session 2026-12-31: old sessions on the NAS

- WIN-15 (`644faa6`): a remembered session that another sign in replaces is now
  also ended on the NAS, in the background and only over the approved
  certificate. New core function `end_session`, which leaves the live session
  alone. 1 core and 4 Windows tests, 4 ways to undo it, each caught. Not tried
  against the real NAS.
- WIN-8 (`bfd175f`): the new test `scripts/windows/test-input.ps1` uses the app
  with a real mouse and keyboard, on the sample library only. It found and we
  fixed: after a click on a photo the keys did nothing, in the grid and in the
  viewer, and Tab did not move in the editor. The menu key, Shift+F10 and Delete
  after a click failed for the same reason. The full test passed with the fixes:
  shortcuts, menus, dragging to Explorer and to another program, zoom and pan,
  the crop with Tab and arrow keys, Space on a video, and "Try again".
- Gates on `bfd175f`: `ci.ps1 all` passes (core 515 passed, 0 failed, 1 ignored;
  app 151/0/0 in Debug and in Release; UI test 90 checks). The installer from
  this commit passed `test-installer.ps1`. SHA-256, replaces the ones below:
  `6AA4AD95F6EB719AD0A1179458640A0DBC9E1CD268698144651B104720916B71`.
- The Windows UI test covers "Try again" after a start without the NAS and a
  recycle bin with 3,000 items (88 checks).

## Session 2026-12-31: second full review

Four independent reviews: core and Mac, Windows app, security and privacy, and a
compile of the Swift code. None found a way to lose an original. Fixed:

- Both apps (`68865f7`, `cb0caa0`): a NAS too old for favorites or subjects is
  named as the reason. The Mac showed an endless spinner for every failed
  collection, search or server filter. A photo changed in place gets its new
  thumbnail on the Mac. Two Mac tests were wrong and are corrected.
- Windows (`8cef025`):
  - an edited copy of a picture without a date got a time shifted by the time
    zone, up to the next day
  - the count could stay too high after a delete in a list without a total
  - "Try again" on the sign in page when the NAS was away at the start
  - signing in under another address or name removes the session of the one before
  - a late refusal of an old session no longer signs the next account out
  - the crop works with the keyboard, and Tab works in the editor
  - Recently Deleted builds views only for what is on screen
  - copies for other programs count as cache and go with "Clear cache"
  - names like `NUL.jpg` get a `_`; smart and shared are read aloud; Undo says
    that albums and favorite marks do not come back
  - Settings and the document say that device trust stays after signing out
- Security: DSM lists the Windows PC under its own name (`68865f7`), the binding
  generator is pinned to a commit, and private names are out of the files
  (`58b88ad`).
- Tests: 1 core, 1 Mac and 9 Windows ways to undo these fixes, each caught. Without a
  test: the thumbnail refresh on the Mac, the look of "Try again", the crop keys.
- Gates on `58b88ad`: `ci.ps1 all` exits 0 (core 514 passed, 0 failed, 1 ignored;
  app 147/0/0 in Debug and in Release; UI test 82 checks). The UI test had failed
  once before at the open Filter panel, not reproduced since. The likely cause is
  another window that took the focus, which closes such a panel; the test now
  tries that step again. Libraries: no known vulnerability. Not run: the Mac gate, see WIN-4.
- The installer was built from `39ee842` and `test-installer.ps1` passed. SHA-256
  of `MySynologyPhotos-Setup-1.0.0.exe`, which replaces the one below:
  `92457B8DF1E220B4A414C7381DEE231F3C7D19C41B91A0B43D5AB307C2920E50`.

## Session 2026-12-31: everything that needed the real NAS

Measured on DSM Photos 1.9.1 with test files that were removed again. The 183
photos and the recycle bin of the user were the same before and after.

- FAV-1 (`bb64f77`, both apps): Favorites works. The NAS filters only with
  `list_with_filter`, version 7, `favorite=[true]`. The core listed exactly the
  one marked photo. Windows has the page again; the Mac page showed all photos.
- Subjects (`bb64f77`, both apps): a subject opens its photos, by `concept_id`
  from version 4. No subject exists on the NAS, see NAS-P1.
- Found on the way (`bb64f77`, both apps): every normal album was marked as smart
  and no album as shared. The real markers are `type` and `shared`. Checked with a
  normal, a smart and a shared album.
- WIN-6 (`928e238`, both apps): the NAS stores the camera's clock as if it were
  UTC, also for a photo with a time zone. Its own Timeline groups by the same
  days as the app (61 of 61 days). Times and date filters now use UTC too: a
  photo of 15 July 2021, 23:30 is shown so and found on that day only.
- R2-3: a second upload of a name answers `blSkip:true` and the core reports it
  as an error. The real reply is the test's fixture now.
- NAS-COMMA-1: upload, delete, undo, list and permanent delete work in a folder
  with a comma in its name.
- Restore (`818ea65`, both apps): a restored photo keeps its rating and
  description, which are in the file, and loses its albums and its favorite mark.
  Recently Deleted says so.
- Albums: a non empty album lists its photos. The old "Recently Deleted" album is
  no longer on the NAS.
- Tests: 9 ways to undo these fixes, each caught. The Swift part was changed
  without a compiler, see WIN-4.

## Session 2026-12-31: open items of the list

- WIN-9 (`3ae5602`): the installer carries the license texts of all 182 Rust
  crates and 10 packages in it, and Settings opens them. The build stops when a
  library has no text.
- Author and copyright in both apps, the installer and the README (`4a511d8`)
  and in the Rust packages (`5d3b7cc`).
- WIN-12 (`e68998a`): tests for a second dialog, the picture key of a reused
  recycle bin path, people names after sign out, and the message when a sign out
  ends an edit. Each failed without its fix. The viewer case stays in `TODO.md`.
- WIN-11 (`4076d93`): the Filter panel was looked at in the library and in a
  search. Found and fixed: it stayed empty when a search started while it was
  open.
- Review of `43afce0`, 7 of 8 findings fixed (`e68998a`). The eighth is on
  purpose: files dragged out are read only, because changes to a temporary copy
  would be lost.
- REV-F2a (`2f6e287`): a restore or delete whose check keeps getting the same
  File Station error stops after 5 answers, about a second instead of 20.
- VC-4 (`987d0da`): a test that an account switch removes the cached originals.
- VC-5 (`240ecbb`): originals that old builds left in the system temp folder are
  removed at the start of the core. Only that exact file name, only files older
  than a day, never folders or links. The rest is VC-5a.
- VF-2 (`1437882`): the recycle bin is walked once per listing, not once per
  page. The kept list is for display only: a restore or a permanent delete still
  asks the NAS about each file. Tests: 7, and 15 ways to break it, each caught.
- R6-10 (`5d3b7cc`): the Rust libraries had 20 known security problems and now have
  none; SQLite went from 3.46.0 to 3.55.0. `scripts/shared/audit-deps.sh` checks
  the libraries of both apps. It exits 1 on the old `Cargo.lock` and 0 now.
- Gates on `5d3b7cc`: `ci.ps1 core` and `ci.ps1 windows` exit 0 (core 512 passed, 0
  failed, 1 ignored; app 133/0/0 in Debug and in Release; UI test 76 checks).
  Not run: the Mac gate, see WIN-4.
- The installer was built again from this and `test-installer.ps1` passed.
  SHA-256 of `MySynologyPhotos-Setup-1.0.0.exe`:
  `1A2794A95DAAD0E24331533975B3BE44C835709B0D78F99CA51318EC65B286D2`.

## Session 2026-12-31: Windows app, the rest of the Mac features

- WIN-5: used with the real NAS. Sign in with a two-factor code and again
  without one, first import, HEIC, video, filters, search while typing, an edit
  saved as a copy, delete, undo and delete again. The 183 photos from before
  were unchanged afterwards. A Shared Space that is off is explained.
- Added (`45fb2a2`): Shared Space in the library and on the map, search while
  typing with dates, drag to other programs, thumbnails from 60 to 400, the day
  that stays in view, zoom slider and mouse pan in the viewer, right click
  menus, undo from the menu and with Ctrl+Z, refresh in Recently Deleted, and
  cache usage, limits and API versions in Settings.
- Two reviews of that commit, 15 findings fixed (`43afce0`). The serious ones:
  after a failed delete, undo brought back an older one; a sign out during a
  delete left its undo to the next account; a drag of photos that were not
  downloaded could have stopped Explorer until they were. 25 mutations of the
  core and 2 of the app, each caught by a test. One new test caught nothing at
  first and was repaired (`818efdc`).
- Favorites removed on Windows (`94819bd`), because the NAS ignores the filter
  and the page showed every photo. The Mac app still has it, see FAV-1.
- Sign out left credentials behind when Windows still listed old ones
  (`1696682`): 33 of 80 rounds before, 0 of 30 after.
- A changed photo without a version from the NAS was never updated in the index
  (`7439931`, shared core, so for the Mac app too).

- Gates on `818efdc`: `ci.ps1 all` exit 0 (core 496 passed, 0 failed, 1 ignored;
  app 128/0/0 in Debug and in Release; UI test 66 checks), then the installer
  was built again and `test-installer.ps1` passed. SHA-256 of
  `MySynologyPhotos-Setup-1.0.0.exe`:
  `03E8F75F4F980FCD2257B05455E0D0F1C280BBB0907E37B85A65FAC633E56146`.

## Session 2026-12-31: Windows app 1.0.0 with a signed installer

- Windows app (`519b217`, `048c4be`, `9ff0f6f`, `392d700`, `2ce7f00`): WinUI 3
  in C# over the shared core, with the features of the Mac app. Plan:
  `documentation/plans/done/2026-12-31-windows-app.md`.
- Signed per user installer (`9676e4e`): install, update over a running app and
  uninstall are tested by `scripts/windows/test-installer.ps1`.
- WIN-1: `setup.ps1` and `ci.ps1` run on Windows, and the core tests pass there.
- VC-2 (`3e0284e`): the core tests need no `sqlite3` program any more.
- R2-11 (`3e0284e`, `884f6cf`): a cache write that fails because the target is
  open keeps the file when the contents are the same. Windows only.
- Found by driving the real app: approving the certificate emptied the password
  box, so the two-factor step failed (`2ce7f00`). `photoscore.dll` carried the
  Windows user name in its source paths (`9676e4e`); the build now refuses that.

- Review of the Windows app, 12 findings fixed (`085a03f`). The serious ones
  could delete another photo than the one meant: a click on an old picture while
  the list loaded again, the grid's Delete button behind the open viewer, and
  moving on in the viewer while a delete was being checked. Selections now carry
  the ids the user saw, and what is covered takes no input. Also: an edit is
  never dropped without a question, copies for other programs are read only, and
  the uninstaller refuses while the app runs. 9 new tests, each core and UI
  check seen failing with its fix taken out. Not covered: WIN-12.
- `installer.ps1` and `build-app.ps1` failed when started from PowerShell 7.
  Both PowerShell versions work now.

## Session 2026-11-29: REV-F2, VC-3 and VC-1

Gates on `159be4d`: `scripts/ci/ci.sh core` exit 0 (Rust 492 passed, 0
failed, 1 ignored), Xcode unit run 529 tests in 56 suites passed,
`ffi-smoke.sh` exit 0, Windows cross check (cargo-xwin, clippy for
x86_64-pc-windows-msvc) exit 0. Both changes had a skeptic review.

- REV-F2 (`19db399`): File Station calls read error codes with their own
  table. 400 to 599 become `UnexpectedResponse`, and 106, 107 and 119 stay
  `Auth`; Foto, Auth, Core.User.Home and Foto.Index keep the common table. A
  refused move, upload or listing no longer sends the user to sign in or asks
  for an OTP, and a poll error after a queued restore or delete keeps the "may
  or may not have finished" wording. New `tests/file_station_codes_mock.rs`
  (8 tests): 7 failed before the fix, and the session code control passed
  before and after. Mutants caught: the CopyMove, Delete, Thumb and Upload
  decoders back on the old table. One equivalent mutant: the `list_folder`
  decode, because `dsm_error_code` already takes every File Station code first.
  The `OtpRequired` branch in the poll can no longer be reached and was
  removed. The two recycle listing error tests were renamed to say they check
  file errors too. Left: REV-F2a.
- VC-3 (`159be4d`): queued local removals are applied by the next grid
  read, delete or store hand back, and an id still queued is never sent to
  the NAS again (an all queued delete makes no network call). Tests
  `a_grid_read_applies_a_queued_local_removal`,
  `deleting_an_already_deleted_id_does_not_call_the_nas_again` and
  `a_delete_sends_only_the_ids_not_already_deleted` all failed first.
- VC-1 (`159be4d`), found again by the VC-3 review, where the queue skip made
  it worse: a delete whose NAS call finishes after a sign out, or a sign in as
  another account, leaves the index and the queue alone. Checked under the
  store guard, so it cannot race the bind that clears the queue. Tests
  `a_delete_finishing_after_an_account_switch_leaves_the_index_alone` and
  `..._queues_nothing` fail with the check removed. The `account.is_none()`
  part is an equivalent mutant (`write_call_context` already refuses a call
  with no session).
- With VC-3 (`159be4d`): a restore applies and then drops the queue (a
  restored photo might come back under a queued id), and after a failed drain
  grid reads stop retrying until a hand back or a delete does. Tests
  `a_restore_drops_the_queued_local_removals` and
  `a_failed_drain_is_not_retried_by_every_read` each fail with their line
  removed.

## Session 2026-11-27 (later): open VF and AV items closed

Five workers each owned one area; each was then checked by a separate agent
that broke the fix in a throwaway clone and watched its test fail. The
orchestrator re-ran every gate on `5027e0c`: `scripts/ci/ci.sh core` exit 0
(Rust 477 passed, 0 failed, 1 ignored, script tests pass), Xcode unit run 529
tests in 56 suites passed, `ffi-smoke.sh` exit 0, Windows cross check exit 0.

- VF-3 (`06c7581`): the upload skip flag reads true, 1 and the strings "1",
  "true", "yes" as skipped. Test failed first: `blSkip 1 must read as skipped`.
- VF-4 (`48a9e1a`): `LoginData` has a hand written `Debug` that hides the sid,
  SynoToken and device ids. Test failed first with the sid printed.
- VF-5 (`b0602e9`): a session that ends during the restore or delete poll keeps
  the "may or may not have finished" wording. Two tests failed first. See
  REV-F2 for the File Station side of this.
- VF-2 test part (`4058f3a`): the in loop trim moved into `push_bounded`, unit
  tested (15000 pushed, a disabled trim fails it) plus an 11000 file mock
  folder. Only the unit test guards the memory bound; the walk cost is still
  open as VF-2.
- VF-12 (`7030891`): three misleading test names fixed. The bare folder delete
  test used to pass on a Decode error from an unmocked listing; it now asserts
  the folder refusal.
- AV-11 (`88b308a`): `list_items` doc now says the unfiltered list is strict.
- VF-6 (`917e381`): a delete during a sync is applied when `run_with_store`
  hands the store back.
- VF-7 (`a45923c`): one case per branch of `index_has_rows`; ten mutants each
  fail it.
- VF-8 (`6b73f6e`): the reconcile path of the previous account check is tested.
- VF-9 (`204c770`, `b98b27d`, bindings `5027e0c`): stale doc comments fixed.
- AV-7 (`3478f2b`): sign out and an account switch drop queued local deletes,
  and originals live in `<cache_dir>/originals`, emptied with the thumbnails.
- AV-8 (`d328c44`): a failed local removal after a successful NAS delete is
  queued and the delete reports success.
- AV-9 (`7c53676`, `5a2f88f`): crawl and reconcile fail when a page brings no
  id not already seen in the pass, stop at 10,000 pages, and refuse an offset
  overflow. The first version compared only with the previous page, so a
  server alternating two pages still looped; the cycle test fails on it. A
  repeated page of zero ids is caught by the page ceiling.
- VF-10 (`b0212be`): dropping `--locked` or the failed count check in the core
  gate now fails a script test.
- VF-11 (`80aae2e`): `*.xcframework/` ignored at any depth; nothing tracked is
  hidden.
- REV-F6 script part (`fb9ae99`, `6cbf018`): `setup.sh --verify` builds
  nothing and fails when the bindgen source is missing. The checker found the
  test only matched the message, so a pass with the same wording got through;
  `6cbf018` anchors it to the status marker and that mutant now fails.
- VF-1 seams (`c4494b0`): the library, search, recycle bin and editor fixes go
  through tested seams; five mutation runs each failed. The views themselves
  remain untested (VF-1 remainder).

## Session 2026-11-27: verification of the 2026-11-26 fixes

Every commit from `1c2c107` to `6e4d397` was re-checked by reverting it in a
throwaway clone and running its tests (report:
`documentation/reviews/2026-11-26-full-repo-review/verification.md`). The
defects that check found, each fixed with a test seen failing first:

- R3-7 regression from `80d4210`: a `taken_at` within a day of `i64::MIN` made
  the whole date histogram fail (`Invalid column type Real`). Such rows now
  count in the Unknown Date bucket (`78772e6`). This was listed as AV-10 and
  called pre-existing, which was wrong: `80d4210` introduced it.
- Recycle guard (`828f948`, `61dbe05` were incomplete): comma lookalikes
  (U+FF0C, U+FE50, U+FE10, U+FE11, U+3001, U+FF64), the NFKC dot forms U+FE30
  and U+FE19, U+2028, U+2029, U+061C, U+00AD and U+2060, and a comma followed
  by spaces and an absolute path are refused. A permanent delete now needs the
  listing to say `isdir: false`; a missing field used to read as a file. The
  recycle thumbnail treats a non 2xx reply as an error. New tests pin that the
  delete check lists the delete's own parent (a mutant listing the root used
  to pass) and that the thumbnail refuses a plain comma (the old test was
  caught by the generic guard first) (`2ad2460`). 13 failing runs: 3 before
  the fix, 2 more by mutation.
- Sync sweep (`05240b6`): tests for the exact 20 percent boundary and for the
  reset of the pending fingerprint after an applied sweep; three mutants each
  fail a test (`5d56183`).
- Mac app: tests for the prefetch total refresh (`25fac1e`) and for
  `dismantleNSView` cancelling a pending video load (`1e86fdd`), each seen
  failing with its fix reverted (`515dbd4`).

Gates on the final tree: `scripts/ci/ci.sh core` exit 0 (Rust 458 passed,
0 failed, 1 ignored, 5 script tests), Xcode unit run `TEST SUCCEEDED` (514
Swift Testing tests in 54 suites plus 6 XCTest), `scripts/macos/ffi-smoke.sh`
exit 0, `scripts/windows/check-core.sh` exit 0. Nothing was run against the
real NAS or in the running app.

## Session 2026-11-26: review, release build, Windows core check

Review fixes (finding IDs from `documentation/reviews/2026-11-26-full-repo-review/`).
Most code fixes have a test that was seen failing before the fix; the failing
lines are in the `fixes/` notes in that folder. Exceptions found by the
2026-11-27 verification: `61dbe05` had no test that guarded its thumbnail
comma check (added in `2ad2460`), `7b296d3` and `7705f48` were checked by
reading only, and several Mac app fixes are tested at the model level only,
not in the view wiring (VF-1 in `TODO.md`). Gates on the final tree, run by
the orchestrator: `scripts/ci/ci.sh core` exit 0 (Rust 449 passed, 0 failed,
1 ignored, 5 script tests), Xcode unit run exit 0 (512 Swift Testing tests in
54 suites plus 6 XCTest, 0 failed, 0 skipped), `scripts/macos/ffi-smoke.sh`
exit 0, `scripts/windows/check-core.sh` exit 0. Nothing was run against the
real NAS or in the running app.

- DSM client (`core/synology-api`): R1-1 redirects refused (`bd53372`); R1-2
  request URL stripped from every network error so the sid and SynoToken no
  longer reach error text (`27f3457`); R1-7 a non 2xx download is an error
  (`9e70dec`); R1-10 inverted version window no longer panics (`9388894`);
  R1-3 a crawl page with an unusable item fails loudly in the strict call
  (`3965787`) and the new `list_items_page` returns the raw count and the
  skipped ids (`fc5042e`); R1-6 File Station paging bounded at 32 pages with a
  no progress check (`baea50e`); R1-4 codes 106, 107, 119 map to `Auth`
  (`e942def`); R1-9 recycle path guard tightened (`da7ffbe`) and a permanent
  delete first lists the parent and refuses anything that is not a listed file
  (`8d60373`), with a comma followed by an absolute path refused (`828f948`)
  and both checks tightened again in `2ad2460`; R1-8 a skipped upload is an error (`7544243`); R1-5 the recycle
  listing keeps the newest deletions at its cap (`2cdae7a`); R1-11 timeouts
  name the real cause (`b443f66`).
- Index and sync (`core/persistence`, `core/sync-engine`): R3-1 and R2-1 sweep
  and delete without one SQL variable per id, tested with 40,000 rows
  (`c4319c2`); R2-4 and R3-4 an empty listing is never applied as deletions and
  a drop above 20 percent of a space with 100 or more rows needs the same
  listing twice (`05240b6`, see SYNC-1 in `TODO.md`); R3-3 in progress crawls
  are rewound on data bearing migrations (`09090ec`); R3-6 a database from a
  newer app version is refused (`0719051`); R3-7 histogram days are floored and
  undated rows use the key `i64::MIN`, so day 0 is the real 1970-01-01
  (`80d4210`, which broke the histogram near `i64::MIN`; fixed in `78772e6`); R3-2 grid reads use the `taken_at` index again (`4aeff57`); R3-5
  a failed COMMIT rolls back (`b0fb201`).
- Facade (`core/photoscore`): R1-3c crawl and reconcile page with
  `list_items_page`, so an item without a thumbnail yet neither ends the crawl
  nor counts as deleted (`ee27208`); R2-2 `delete_assets` refuses in the core when the recycle
  bin is Disabled and sends no delete request (`8ab1b83`); R2-5
  `restore_session` validates with an authenticated call (`5ec9f7e`); R2-6 a
  delete during a crawl queues the local removal (`1974d3f`); R2-8 the index is
  bound to host plus user and cleared on a mismatch (`5945810`), an index with
  no recorded owner is cleared unless empty (`0c3271c`), and a sync built under
  the previous account writes nothing (`07c86b4`); R2-10 partial restore and
  empty keep the error kind and count (`1572682`); R4-12b a failed reindex
  after a successful edit upload no longer fails the save (`641aa16`); R2-12 unique
  temp names for concurrent thumbnail writes (`6bc245f`). Test mock updated for
  the delete file check (`6d5c7c5`). The exported UniFFI surface is unchanged;
  the bindings were regenerated for doc comments only.
- Mac app (`platforms/macos`): R4-1 and R5-9 Sign Out clears the session under
  the host it was saved with (`448be63`); R4-3 unit tests no longer touch the
  real certificate pin store (`7b296d3`); R5-1 returning to Library restores the
  library source (`9fad604`); R5-5 and R5-7 a sidebar change drops the search
  and a superseded search run is ignored (`fdf4855`); R5-2 and R5-6 live grids
  are displayable after a full first page and refresh their total on reload
  (`25fac1e`, the test that pinned the spinner defect was replaced); R4-5
  Recently Deleted reloads after a partly failed restore or delete, with the
  "restored N of M" test (`9748c09`); R4-6 a right click on an unselected bin
  entry acts on that entry alone (`835e183`); R4-2 a late detail image load is
  discarded (`8b46a9c`); R4-11 and R4-12 a failed editor save is shown and the
  edited file name carries the date (`465d445`); R4-4 a pending video download
  no longer plays after the viewer closes (`1e86fdd`); R5-4 section identifiers
  stay unique (`1016098`) and the app uses the core's undated key (`d2aa0c1`);
  R5-12 unplottable map coordinates are dropped (`80363c0`).
- Adversarial pass on the core fixes (11 findings, notes in the `fixes/`
  folder): AV-1 the tightened recycle guard refused any path with a comma and
  any name without an extension, which blocked a whole restore or empty batch.
  Fixed in `61dbe05`: two of its tests failed first; the third (the thumbnail
  comma) passed without the fix and was corrected in `2ad2460`. The rest are open under AV-2026-11
  in `TODO.md`.
- Scripts and docs: R6-7 `setup.sh` rejects unknown arguments (`d2758a0`); R6-6
  `test.sh` and `test-app.sh` fail closed (`ad4d57d`); R6-5 the core gate uses
  `--locked` and fails on zero tests, and the `ci.sh` swift FAIL path is now
  falsified with four mutants (`88a6c1a`); R6-8 the xcframework staleness check
  counts `uniffi.toml`, the toolchain pin, the `Makefile` and deleted sources
  (`02b7301`); R6-1 the dmg is named from the app version plus the commit and a
  dirty tree is refused (`2073e2c`); R6-11 docs drift (`488cf68`, `ac61709`);
  R6-9 unused dependencies dropped with the lock file (`e18512b`); R6-4
  the TODO claim that `ffi-smoke.sh` reported success on a failed compile was
  wrong, and the `|| true` was replaced rather than dropped (`7c399b9`, below).

- BUILD-1: the release build of the core failed on macOS 27.0 with Xcode 27.2
  (`can't find crate for time_macros`), so the app could not be built or
  tested. With `MACOSX_DEPLOYMENT_TARGET` set, the release profile's
  `strip=debuginfo` left the proc-macro dylib with a mis-aligned LINKEDIT string
  pool and dyld refused to load it. `[profile.release.build-override] strip =
  false` in `Cargo.toml` (`a911257`). Matched pair, clean rebuild of
  `time-macros` each time: deployment target 26.0 with default strip exits 101,
  the same with the override exits 0, and no deployment target exits 0. After
  the fix `make bindings` exits 0 with an empty bindings diff, and the Xcode
  test run passes: 498 tests (492 Swift Testing in 52 suites plus 6 XCTest),
  0 failed, 0 skipped.

- WIN-1, core cross check: `scripts/windows/check-core.sh` ran for the first
  time. The whole workspace with all targets type checks for
  `x86_64-pc-windows-msvc` with 0 warnings, from a fresh target directory too
  (so the C code in ring and the bundled SQLite compiles), and clippy with
  `-D warnings` is clean for the target. No core change was needed. The script
  now runs that clippy step as well (`5362d54`). Falsified both: a `cfg(windows)`
  type error made the check exit 1, and a `cfg(windows)` lint made the clippy
  step exit 1, each restored afterwards.
- `scripts/windows/setup.ps1` (`7705f48`): installs the pinned toolchain with
  clippy and rustfmt instead of stable, checks for the MSVC toolset through
  vswhere, looks for the bindgen where it really is, and the first check no
  longer parses as `Have("rustc" -and ...)`. Not executed, see WIN-1.
- `.gitattributes` (`2140744`): LF in the repository and for shell scripts in
  the working tree. `git add --renormalize .` changed no tracked file.

- `scripts/macos/ffi-smoke.sh` (`7c399b9`): updated to the current `thumbnail`,
  `login` and `Connection` signatures, the `|| true` on the compile is gone,
  and the module cache and data directory live in the script's own work
  directory (it also honours `TMPDIR`). Measured: exit 0 with SMOKE PASS, and a
  copy with the stale `Connection(...)` call exits 1 with the compiler error.

- R6-2: `.gitignore` now covers the old layout leftovers (`/app/`,
  `/PhotosCore.xcframework/`, `/dist/`) and `*.dmg`, so a `git add -A` on an old
  checkout cannot push them. `git check-ignore` lists all three.

## Session 2026-10-16: platform layout, local CI, recycle errors, albums API

- Platform layout (plan `documentation/plans/done/2026-10-16-platform-layout-restructure.md`):
  build outputs under `build/macos` (`439c974`), bindings to
  `platforms/macos/Generated` (`93177b3`), the app to `platforms/macos` (`7b583a3`),
  scripts split into shared, macos and windows with `scripts/test.sh` as the
  dispatcher and the old target names as aliases (`92b7b19`), docs and paths
  (`ff283b8`). `make clean` no longer deletes the tracked bindings.
- The xcframework staleness phase never ran on a no op build (an output and no
  inputs); it now always runs, checked by touching a core file (`e17430f`).
- `cargo fmt` over the workspace (`423698c`, `b4f6d6a`) and the photoscore clippy
  warnings (`375c156`).
- Local CI: `scripts/ci/ci.sh core|macos|all` (fmt, clippy, test, script tests,
  Swift counts from the xcresult), `scripts/ci/ci.ps1` for Windows, and
  `scripts/windows/check-core.sh` (`5e2e903`). `scripts/tests/test-ci.sh` drives
  ci.sh against throwaway workspaces in `$TMPDIR`: 7 cases pass, and two mutant
  copies of ci.sh each made it fail.
- Manual only GitHub workflow, `workflow_dispatch` with every job guarded to
  `refs/heads/stable`, calling the local scripts (`9f41142`).
- Windows handover prompt: `documentation/platforms/windows-handover.md` (`fe121f2`, paths updated after the move).
- Recently Deleted surfaced an empty bin for any non auth error on the recycle
  root. Now only 408 at the root means empty; subfolders skip only 407 and 408;
  everything else propagates (`bd5cdc2`). Falsified: with the old behaviour, 4 of
  6 new tests fail.
- Albums API groundwork in `synology-api`: `create_album`, `add_items`,
  `remove_items` restored (`cc2c962`), new `list_album_items` (`9c4f341`).
  Measured on the NAS: Browse.Album max v5, Item v7, NormalAlbum v4; album list
  without `additional` is error 101; a missing `album_id` is error 609. Falsified:
  renaming the `album_id` key fails 2 of 4 album item tests.
- Measured by the orchestrator, `scripts/ci/ci.sh all` on the final tree: fmt,
  clippy, test, scripts and swift all PASS; Rust 385 passed, 0 failed, 1 ignored;
  Swift 498 passed, 0 failed, 0 skipped.

## Session 2026-10-16: recycle bin check before every delete

- Every everyday delete reads `SYNO.Core.User.Home` `enable_recycle_bin` first,
  fresh per request. Off: a "Recycle Bin Is Off" notice with the DSM setting path,
  and the core delete is never called. Unknown (e.g. a non admin account): the
  confirm says the delete may be permanent. On: the old confirm. A failed check
  stops the delete and shows an error (`b5a3d2b`, `191915d`, `4da7a7f`).
- Delete and undo errors were never shown anywhere (`DeleteController.errorMessage`
  had no UI); they now raise an alert (`4da7a7f`).
- Falsified by the worker per test, and independently by the orchestrator:
  removing the disabled guard fails `disabledRecycleBinRaisesNoConfirmAndNeverDeletes`
  and `recycleBinStatusIsFetchedOnEveryRequest`.
- Measured on the final tree: `cargo test --workspace` 364 passed, 0 failed,
  1 ignored. Swift unit tests 498 passed, 0 failed, 0 skipped.

## Session 2026-10-16: real NAS delete and restore verification

With Sahil's go ahead, on one real photo (`IMG_7517.PNG`, 900,892 bytes,
`/home/Photos/MobileBackup/iPhone/2026/07`) using the app's exact calls:
- `SYNO.Foto.Browse.Item delete` (v7) moves the file to
  `/home/#recycle/Photos/<same relative path>` within 1 s, same size; the
  original path then returns 408.
- Restore with `SYNO.FileStation.CopyMove start` (`overwrite=false`,
  `remove_src=true`) completed in under 1 s: the recycle path returns 408 and the
  file is back at its original path, same size. Photos re-indexed it within
  seconds under a NEW id (see TODO).
- Permanent delete with `SYNO.FileStation.Delete start` on a probe file of our own
  (never a photo) finished within 2 s. Both are well inside the 20 s poll budget.
- File Station returns 408 for a missing file or folder (CONFIRMED). DSM leaves
  the emptied recycle folders in place, so polling ends on "file not listed"
  rather than on 408 for the folder; both are treated as done.
- `SYNO.Core.User.Home get` reports `enable_recycle_bin: true` for user homes.

## Session 2026-10-16 (parallel batch): cleanup, tests, build infra

- Removed the superseded trash-album flow from the core: seven FFI methods
  (`delete_to_trash`, `restore_from_trash`, `fetch_trash`, `trash_count`,
  `reconcile_trash`, `ensure_trash_album`, app-trash `permanently_delete`), their
  helpers, tests and fake stubs. `trash_lock` stays: `delete_assets`,
  `restore_recently_deleted` and `empty_recently_deleted` share it, and its test
  now targets `delete_assets` (falsified) (`c469e53`).
- Persistence migration v5 clears legacy `in_trash` flags, so assets the old flow
  hid reappear in the grid. Local index only, columns kept. Dead persistence trash
  methods removed (`59a82a8`). Unused album create/add/remove writes removed from
  `synology-api` (`86864c6`); see TODO Albums for how to recover them.
- Delete confirm gate tests: no confirm without a request, none after cancel,
  double confirm deletes once, restore never permanently deletes, and both dialog
  wordings are pinned. Each falsified (`8445919`, project file `1740487`).
- Photo editor loads its source through the shared `OriginalImageCache` instead
  of downloading every open; read only, cached bytes unchanged (`f09ce61`,
  `8ba6bdc`). Swift 6 isolation warnings in `GridZoomModel` and `ThumbnailCache`
  fixed (`07790d4`).
- VoiceOver labels on grid cells ("Photo, date, filename, selected") and the zoom
  slider (UX review #8) (`18c03b5`).
- Clippy is clean on every crate (`d8ac5b0`, `2d38470`); the pinned toolchain now
  ships clippy and rustfmt. The old "63 warnings" figure was wrong: 45 in
  `synology-api` and `sync-engine`, 5 in `persistence`.
- xcframework self heal also rebuilds on `Cargo.toml`, `Cargo.lock` or `.udl`
  changes, with a shell test of the staleness check (`a1ca310`). Defensive
  `.gitignore` patterns for session files, keys, env files and profiles
  (`881e5c9`).
- DSM password removed from TODO.md, where it sat in plain text in this public
  repo since `db2a439` (`baf7b6f`). Still in history; rotation is the fix.
- Measured by the orchestrator on the final tree: `cargo test --workspace` 356
  passed, 0 failed, 1 ignored (down from 385 because tests of removed code went
  with it). Swift unit tests 490 passed, 0 failed, 0 skipped. Migration test
  falsified independently.

## Session 2026-10-16: recycle guards, test script, stale TODO cleanup

- Recycle restore and permanent delete now refuse any path outside
  `/home/#recycle/Photos` (traversal safe; a whole batch is checked before the
  first request is sent) (`dce9c23`).
- Restore refuses a name clash at the destination. Restore and permanent delete
  now poll the recycle folder until the file has actually left it (about 20 s
  timeout) before reporting success (`d7d5cef`).
- The core is built for the app's macOS 26 deployment target, `scripts/test.sh app`
  runs only the unit tests, and `ADHOC_SIGN=1` signs ad hoc for shells that cannot
  see the login keychain (`05dd0e3`). Swift bindings regenerated (`848d47a`).
- `Session` has a manual `Debug` that redacts `sid`, `syno_token` and
  `device_did`, so a stray `{:?}` log cannot leak them (`772f6ed`).
- The "Skip certificate check" toggle is no longer persisted: it always starts
  off, and a value saved by an older build is removed on load (`b4220aa`).
- Unit test runs no longer touch the user's real keychain items. Under the
  XCTest host every keychain service gets a `.tests` suffix and launch skips
  session restore and the legacy pin migration. Ad hoc signed test builds have a
  new signature each build, so reading the real session item raised a login
  keychain password prompt on every run (`b52b7f1`).
- Measured: `cargo test --workspace` 385 passed, 0 failed, 1 ignored (the real NAS
  test). Swift unit tests 474 passed, 0 failed, 0 skipped. Every new test was
  falsified (fix reverted, test watched fail, fix restored).
- Moved here from TODO.md because they are already shipped:
  - Edit (crop/rotate): saves a new asset into `/home/Photos/Edited`, original
    untouched (`82b9995`).
  - Detail viewer performance: two tier `OriginalImageCache`, downsampled decode,
    thumbnail first (`996b061`, `048d6d5`, `c9fc8b3`).
  - xcframework self-heal: `scripts/macos/xcodegen/ensure-xcframework.sh` rebuilds when
    `core/**/*.rs` is newer (`67c1e89`).
  - Real delete UI: grid key, context menu, toolbar, viewer, confirm alert, Cmd-Z,
    Recently Deleted restore and confirmed permanent delete.
  - Grid date-section headers and non-destructive editing (Phase 3+ items).

## Session 2026-07-26 (cont.): renamed the app to MySynology Photos

- Full rename of the APP (not the core) to avoid using Synology's exact product
  name as our app name. Display name "MySynology Photos" (via
  `INFOPLIST_KEY_CFBundleDisplayName`); product/module/target `MySynologyPhotos`;
  bundle id `se.agnihotri.mysynologyphotos`; source dirs `platforms/macos/MySynologyPhotos*`;
  project + schemes `MySynologyPhotos`; Keychain/UserDefaults/queue keys under
  `se.agnihotri.mysynologyphotos.*`; dmg/scripts updated. The changed bundle id
  orphans the old Keychain session, so a one-time re-login to the NAS is
  expected.
- Deliberately NOT renamed: the Rust core (crate `synology-api` etc. and the
  `PhotosCore` framework are internal, and `synology-api` is a nominative,
  factual name for a Synology API client), and the many "Synology Photos"
  references in the core/docs that describe Synology's ACTUAL product/API we
  integrate with (nominative use, correct to keep). Historical planning/research
  docs keep the old name as accurate dated records.

## Session 2026-07-26 (cont.): DMG installer

- Two ways to build a distributable `build/macos/dist/SynologyPhotos-<version>.dmg` (Release
  `.app` next to an `/Applications` alias, the standard drag-to-install layout),
  both sharing ONE packaging source of truth so they never drift:
  - CLI: `make dmg` / `scripts/macos/package/dmg.sh` (builds the Release app with
    xcodebuild, then packages).
  - Xcode: an **`Installer` aggregate target + scheme** (`aggregateTargets` in
    `project.yml`). Select the Installer scheme and Build; it depends on the app
    target so Xcode builds the app with its OWN build (no nested xcodebuild
    hang), then a build phase packages it. Defaults to Release.
  - Shared helper `scripts/macos/package/dmg-from-app.sh` does the staging,
    `/Applications` alias, signing-team gate, and `hdiutil create`; both entry
    points call it on an app they already built.
- Zero extra tooling (uses `hdiutil`); `dmg.sh` is self-healing (rebuilds the
  xcframework first, regenerates the Xcode project if missing); version derived
  from the latest git tag. `build/` is gitignored.
- Signing pinned to the Agnihotri AS team (`5W67TF3579`) explicitly in the
  script, NOT another signing identity that is also installed on this machine
  (it belongs to a different team, so it is never eligible once this team is
  pinned). After the build the script VERIFIES the app's `TeamIdentifier`
  matches and refuses to package an unsigned/ad-hoc or wrong-team build.
  Override with `DEVELOPMENT_TEAM` / `CODE_SIGN_IDENTITY` env vars for a future
  Developer ID + notarize path. Currently Apple-Development signed and NOT
  notarized, so an unregistered Mac needs a right-click -> Open the first time.

## Session 2026-07-26 (cont.): Map view, UX quick wins, map-cluster-into-grid

- **Map view.** New `Map` sidebar destination plotting located photos on an
  `MKMapView` with clustering (`globe.americas` glyph). Core exposes per-asset
  GPS: `Asset.latitude`/`longitude` parsed from Browse.Item `additional.gps`,
  schema v4 (`requires_recrawl`, so first launch re-crawls to populate coords),
  a `located_assets(space)` query + facade (`697dc01`); Swift test-double
  fallout `68d4f0b`. App map + sidebar + routing `71a7a91`. Re-verified against
  the real NAS: 165 items, 88 located, correct lat/lon at Browse.Item v2.
- **Map clusters open in the REAL grid.** Tapping a cluster/pin now routes those
  photos into the shared library grid via a new `WindowedDataSource.fixed`
  source (`73353ec`), so they inherit selection, real delete (recycle + undo),
  the full detail viewer (stills + inline video), and context menus, replacing
  the earlier lightweight sheet/`MapPhotoDetailView`. Back control returns to the
  pins; any sidebar row exits; deleting inside a cluster prunes the removed items
  in place (`DeleteController.lastDeletedIds`). `6d0e07f`.
- **Apple Photos UX quick wins** (`7acf512`/`d7c5d9b`/`494b017`/`fbbf0ce`/
  `2322c48`): circular People tiles; Subjects section hidden (dead on this NAS,
  case kept); native menu bar (Undo Delete / Select All / Delete / Zoom /
  Show-Hide Sidebar & Info) via `FocusedValues` + responder chain; right-click
  context menus on grid/viewer/recycle bin; header controls moved into a native
  window `.toolbar` with Sign Out relocated to an Account menu.
- **Date scrubber constraint spam** silenced: its 0x0-at-creation frame fought
  the label's required insets; made the trailing/bottom insets non-required
  (`99afb50`).
- Also fixed `scripts/test.sh` to find the Cargo workspace at the repo root
  (`42ad949`). Full app suite green throughout: 460 -> 463 tests, 48 suites.
- **Thumbnail error-page bug** (reported as "Places drill-in empty"): probed the
  real NAS and found the Place tile DID open its 1 photo, but the photo
  (`IMG_8550`, just restored in delete testing) had its `sm/m/xl` thumbnails
  still `converting`, so the Thumbnail endpoint returned HTTP 404 + an HTML
  error page. `fetch_thumbnail` ignored the status and `map_binary_or_error`
  only rejected `application/json`, so the HTML was handed back as image bytes:
  the UI decoded garbage (`CGImageSourceCreateThumbnailAtIndex failed [-50]`)
  and showed a permanent grey cell. Now both the non-2xx status and a
  `text/html` body are rejected, so the cell shows a placeholder and re-fetches
  once the NAS finishes converting (`a95580e`, +1 envelope test). The app's
  thumbnail cache already avoided negative-caching, so no app change was needed.
  Follow-up after the user saw the cell still blank (the sized thumbs stayed
  `converting`): added a `Preview` thumbnail size and a cache fallback that
  retries `preview` (which the NAS generates first, so it is `ready` when
  sm/m/xl are not) when the requested size fails to fetch or decode, caching it
  under the requested size's key so it is transparent (`20b2070`, +1 test).
- **Map cluster grid could not scroll**: opening a cluster re-mounts the shared
  grid controller right after the Map's `MKMapView` is torn down, whose layout
  pass left the grid's scroll view sized to the viewport rather than its
  content. `applySnapshot` sets items but never re-derives the flow layout's
  content size, so the cluster was unscrollable. Added `relayoutAfterRemount`
  (invalidate the flow layout + reset the clip view) called after the cluster
  snapshot (`b39f6aa`). Needs visual confirmation (GUI-layout timing, not
  unit-testable).

## Session 2026-07-26: People + Geolocation Quick Filter

- The library Quick Filter now offers People and Geolocation facets alongside
  file type / date / rating. These are server-side `Browse.Item` clusters with
  no local-index column, so selecting one routes the grid through a live remote
  fetch (`filterItemsRemote`) rather than the local `filterAssets` path; the
  popover loads both cluster lists on open, disables the local-only file-type
  and rating controls while a person/place is chosen (they do not combine with
  the server query), and combines the date range on either route. Core query
  builder + facade `2e7f96c` (6 `filter_items_mock` tests pin the wire shape:
  person-only/geo-only omit unset params, all-set omits the unreliable `type`,
  envelope errors map through); app wiring `206f7d1` (4 new
  `WindowedDataSource` remote-filter tests). Favorites stays out: no server read
  filter and no local column on this NAS.
- Fixed `scripts/test.sh` to find the Cargo workspace at the repo root (it was
  looking for `core/Cargo.toml` and silently skipping the whole Rust suite),
  `42ad949`.
- Full suite green after the change: core workspace all passing (incl. the 6 new
  filter tests); app 446 tests in 46 suites, `** TEST SUCCEEDED **`.

## Session 2026-07-25 (cont.): media enrichment, viewer polish, real delete

- **Media model enrichment** (schema v3): Live Photo `.MOV` clips now classify as
  Video via the item `live_type` field (`69b6eba`), and each asset carries EXIF
  (camera/aperture/exposure/focal/iso/lens), description, rating, and video
  metadata pulled from Browse.Item `additional` (`75c96c2`, bindings `08932bd`).
- **Library-load fix:** the enriched `additional` is rejected by Browse.Item at
  version 1 (DSM error 120), so the crawl is pinned to version 2 and search keeps
  its own lean `additional` on version 1 (`d7766a5`). This was breaking the whole
  library load after enrichment.
- **Detail viewer polish:** real EXIF/rating/video metadata in the info panel
  (`f1cd6bd`), click-drag pan when zoomed (`b9c77be`), and a layout-warning fix
  plus real `.MOV` playback (`6f4f2bc`).
- **Real delete (design pivot).** The hybrid trash-album delete shipped first,
  then was replaced: it left photos in the Synology library (still visible in the
  web app), which is not what delete should mean. New model: everyday Delete is
  the real Foto delete (removes from the library everywhere, lands in the DSM
  recycle bin), recoverable via a File-Station-backed Recently Deleted. VERIFIED
  end to end against the real NAS: delete to `#recycle`, `FileStation.Thumb` works
  on recycle paths, `CopyMove` restore with `remove_src=true` plus a Foto reindex
  brings the photo back into the library. Core: `8dfc989`/`a7f4cea`/`64c3216`/
  `a72598f`. UI (real delete in the grid and full-photo view, RecycleItem-based
  Recently Deleted with thumbnails/restore/permanent-empty, and a Refresh):
  `6863836`/`5de5bb9`/`df1715b`/`6b8f418`/`ce5a4d6`/`81dfc82`. Cleanup done: the
  vestigial NAS "Recently Deleted" album was removed and the local `in_trash`
  flags cleared. Follow-up owed: delete the now-dead trash-album methods from the
  core. 347 app tests green; ~343 core tests green.

## Session 2026-07-25: detail viewer rework (Apple Photos parity)

Fixed the black box and reworked the detail viewer to Apple's full-pane model.
Plan: `documentation/plans/done/2026-07-25-detail-viewer-rework.md` (DONE).

- Root cause was NOT the inline video work: the library is all `photo`/`live`
  (zero `video` items), so everything took the QuickLook branch, which showed
  black because of a silent error catch plus a zero-framed `QLPreviewView`.
- Detail photos now render as a real `NSImage` with explicit loading and error
  (plus Retry) states, never a silent black frame (`3494aac`).
- Viewer moved out of the `.sheet` into the split-view detail pane, so the
  sidebar stays visible and it fills the pane; the grid stays mounted so back is
  instant (`2863284`).
- Toolbar with a Back chevron, a zoom slider bound to magnification, and the
  info toggle; Cmd+Up / Escape / Back return to the grid.
- Cmd+Down opens the selected photo into detail (`b944a99`).
- Verified: clean build, and the full unit suite green (296 tests) run
  independently. Visual confirmation by the user against the running build.

## Session 2026-07-25: About window + Synology API version documentation

- Native About window showing app version, build git SHA, Rust core version, and
  the key Synology API versions (`748c1ba`); build-time git SHA injected into a
  generated Swift source (`9bc9fa5`); `documentation/synology-api-versions.md`
  as the single source of truth for every API and its pinned version (`ee7c634`,
  DSM version filled in `3631ed9`). 4 new unit tests, suite green.

## Session 2026-07-25: delete-semantics + album-mutation probes

Empirical probes against the real NAS that unblock the delete/manage phase.
Verdict + shapes in `documentation/phase0-probe-results.md` and
`documentation/plans/2026-07-25-phase2-manage-implementation.md` section 0
(`0bcc256`).

- Proved end to end (on one authorized victim, backed up and fully restored)
  that `SYNO.Foto.Browse.Item delete` is a soft delete: it drops the item from
  the Photos index and moves the original to the home `#recycle`, but Synology
  Photos exposes no trash/restore API and `SYNO.Core.RecycleBin` is config only.
- Verified the album-mutation API reversibly: create (`NormalAlbum.create`),
  add (`add_item`), remove (`delete_item`), delete album (`Album.delete`).
- Confirmed File Station is available for recycle recovery, and that
  `FileStation.Upload` needs the SynoToken in the URL query.

## Session 2026-07-25: keyword search

Read-only toolbar search reusing the existing browse item decoder end to
end, verified against the real NAS. Brief: `.superpowers/sdd/feature-search-brief.md`.
Plan + probe transcript: `documentation/plans/done/2026-07-25-search.md`.
Report: `.superpowers/sdd/feature-search-report.md`.

- Core: `search()` in `synology-api` (`75da3eb`) calling `SYNO.Foto.Search.Search`
  with the confirmed real method `list_item` and param `keyword` (both `list`/
  `search` and `query` were tried and rejected by the real NAS). Reuses the
  existing `RawItem`/`Asset` decoder unchanged, since search results are flat
  and the same shape as `Browse.Item`. `search_assets` facade in photoscore
  (`c505c34`); bindings regenerated (`dcdedb0`).
- App: toolbar `.searchable` field, debounced 300ms, wired into
  `WindowedDataSource` as a third fetch source alongside space and discovery
  collection (`3af55b7`). Empty query returns to whatever the sidebar was
  showing; a genuine no-match shows a clean "No Results" empty state.
- Confirmed against the real NAS: keyword "food" returned 2 real photos
  (IMG_1619.JPG, IMG_1570.JPG) through the full app path (`PhotosCore::
  restore_session` -> `search_assets`, no OTP needed via saved device token);
  a nonsense keyword returned a clean empty list.
- Deferred, logged rather than guessed at: `SYNO.Foto.Search.Filter` facets
  (camera, geocoding, time buckets, etc.) are confirmed present and working
  but not wired into the UI this pass; plain keyword search shipped instead.
- cargo test --workspace: 213 passed, 0 failed. Xcode: BUILD SUCCEEDED;
  unit tests 225 passed in 25 suites.

## Session 2026-07-25: discovery browse (People, Places, Subjects, Tags, Favorites)

Read-only sidebar destinations reusing the existing pipeline end to end,
verified against the real NAS. Brief: `.superpowers/sdd/feature-discovery-browse-brief.md`.
Plan + probe transcript: `documentation/plans/done/2026-07-25-discovery-browse.md`.
Report: `.superpowers/sdd/feature-discovery-browse-report.md`.

- App: sidebar gains People/Places/Subjects/Tags/Favorites under a new Discovery
  section; tile grids (cover + name/"Add Name" + item count) drill into the
  existing `PhotoGridController`/`WindowedDataSource`, which now windows either
  a space's local index or a live discovery-collection fetch (`85e84d2`
  through `9422f1f`).
- Core: `Person`/`Place`/`Subject`/`Tag` models, `discovery.rs` listers,
  `Browse.Item` collection filter (`person_id`/`geocoding_id`/`general_tag_id`
  bare int, `favorite=true`), photoscore facade
  (`fetch_people/places/subjects/tags`, `fetch_assets_for`).
- Confirmed against the real NAS: 4 people (all with covers), 22 places
  (11 in Norway/Oslo), 0 tags (none created yet), 4 subjects (Food, Nature,
  Animals, Transportation). `fetch_assets_for(Person(...))` returns real
  photos.
- Deferred, logged rather than guessed at: Subjects (Concept) has no working
  photo filter on this NAS (every candidate param/API tried was rejected or
  silently ignored); Timeline was not probed this pass.
- cargo test --workspace: 200 passed, 0 failed. Xcode: BUILD SUCCEEDED;
  unit tests 215 passed in 25 suites.

## Session 2026-07-24/25: real-NAS bring-up, fixes, hardening

Note: the history was rewritten after this session (author names), so 31 hashes from
here to the end of the file no longer exist in the repository and cannot be looked up.
They stay as a record of the order of the work. The list is in
`documentation/reviews/2026-11-26-full-repo-review/fixes/fd-scripts-docs.md`.

- Test pollution of real UserDefaults diagnosed: test suite wrote fixture host/username into `.standard` because `LoginPreferencesStore.save()` used `.standard`. Real prefs cleared; injection fix tracked in TODO. (in progress)
- Crawl errors now surface in the UI with a Try Again button instead of an infinite "Importing..." spinner (`0a0b34c`). Closes the gap that hid the error-119 bug.
- Signing team applied project-wide so the test bundle loads; whole suite runs again (`dea8221`). The "remember-me test failure" was this team mismatch, not a logic bug.
- Sign with the Agnihotri AS Apple Developer team (`5W67TF3579`) + bundle identifiers moved to `se.agnihotri.synologyphotos.*` (`0137ded`). They are `se.agnihotri.mysynologyphotos` today. Stable signature ends the repeated keychain prompt.
- All commit authors rewritten to `Sahil Agnihotri <sahilagnihotri@ymail.com>` and force-pushed (verified zero content change).
- Repeated keychain prompt fixed: public cert-pin moved out of Keychain to Application Support with one-time migration; stable dev signing (`eeabc83`).
- Continuous idle grid thumbnail flicker fixed: guard duplicate `applySnapshot`, no-op re-configure of the same asset, nonisolated memory-cache peek (`9f0cd36`).
- Schema migration that adds a data-bearing column now resets the crawl barrier to force a backfill re-crawl; no more hand-clearing the DB (`f78e511`).
- Thumbnails/downloads now key on `unit_id` (from `additional.thumbnail.unit_id`), not the item id, which returned an HTML error page and blank thumbnails (`3630c70` + core in `c0fcbeb`). Verified real JPEG bytes end to end.
- Browse/thumbnail/download now send the `X-SYNO-TOKEN` header; fixes Synology error 119 that left the crawl empty (`8f6d973`). Verified crawl imports 151 photos.
- Empty-library state shows a clear "No Photos" placeholder instead of a blank void; space switch triggers a crawl (`bc48af8`).
- Leaf-certificate pinning via a custom rustls verifier (exact DER match) instead of add_root_certificate, which failed the handshake against the NAS leaf cert (`00b3f49`).
- Grid snapshot crash on login fixed: `diffable` made optional with a pending-snapshot catch-up (`d96686d`).
- Login hardening: host normalization, TOFU cert pin, device-token 2FA (skip OTP after first), no password in error messages, remember-me, show/hide password toggle (`7e6683e`, `965aa39`, `7cac4ef`, `3b7b41a`, `7249e6e`).
- Self-healing xcframework rebuild when Rust sources are newer than the built lib (`67c1e89`), which had been serving stale binaries. Corrected 2026-10-16: an earlier version of this line cited a hash that does not exist.
- CLAUDE.md documents real-NAS debugging: device-token OTP reuse + verified API gotchas (`10fdeac`).
- Apple Photos UI + keyboard design spec (`c0fcbeb`); Phase 2 plan + project regen (`f505790`).

## Milestone reached

Full read pipeline verified against the real NAS: login (2FA + device token) -> TLS leaf-pin over Tailscale -> crawl -> local index -> real thumbnails rendering in the grid -> QuickLook detail. 151 dummy photos import and display.

## Planning and setup (earlier)

- Design doc written, adversarially reviewed, approved (`df0e635`, `d478428`, `5777cc4`); feasibility research digested (`28d04ad`); rules + safety invariants in CLAUDE.md (`9831ef8`); setup + test scripts (`1379dd1`, `68dfa29`); Phase 0+1 plan + interface contract (`4cd187b`).
- Task 1 toolchain (`fb0eeb6`); Task 2 workspace + 5 crates (`b0458c3`); Task 3 probe doc (`93d194f`); Task 4 gitignore + Cargo.lock (`cfc9360`, `38fecb6`); Task 5 models + CoreError (`8a628e8`); Task 9/12 API.Info + cert probe (`54856ae`).
