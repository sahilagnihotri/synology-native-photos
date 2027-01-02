# TODO — synology-native-photos

Only pending work. Completed items live in `Fixed.md`. Live scratch progress in `.superpowers/sdd/progress.md` (gitignored).

Last Updated: 2027-01-02 (Mac app brought up to Windows, see `Fixed.md` and `tasks.md`. Packages: installer in `build/windows`, `.deb` and `.rpm` in `build/linux/out`)

## 2027-01-02: the Mac app gets on par with Windows

What is in flight is in `tasks.md`, what is done in `Fixed.md`. Open:

- [ ] MAC-3: `scripts/ci/ci.sh` cannot run its Swift stage inside the agent
  sandbox (xcodebuild may not write `info.plist` in its own build folder). Run
  that stage as a bare `xcodebuild test`, or the script from a normal terminal.
- [ ] MAC-4: nothing of this work was tried in the running app or against the
  real NAS, only with unit tests and a fake core (as REV-F7). Try: delete more
  than 100 photos and undo, sync with a selection and an open photo, sign out and
  in as another user, save a turned panorama, browse during a Refresh, open
  a large video, change an album and a favorite, Save a Copy. Editor: Quit with
  unsaved edits and during a save, Tab through the crop handles, Escape, the
  questions and Try Again. Change the sidebar row, search and filter with a photo
  open. Drag a photo and a video to the Finder. Arrow keys in Recently Deleted.
  After Select All in a library that is not loaded to the end: a plain click on a
  photo shows no notice, one drag shows exactly one. Pinch on a trackpad, and the date
  scrubber stays while the mouse is on it. Look at the settings window, the message
  that the NAS is still finishing after a Cancel, and the notice about kept edits on
  the sign in screen.
  Undo on all three systems: the core compares the `total` of File Station with what
  it listed. That was never seen from the real NAS. If it counts differently, undo
  restores nothing and says so.
- [ ] MAC-22: build the Windows app and its installer again. `PhotoActions.cs` and
  `MainWindow.xaml.cs` of the WinUI app changed (`5b160cf`, `abe019e`, `efa330d`,
  `d97596a`) and cannot be compiled on a Mac. The same changes are built and tested
  in the Linux app.
  Checked on 2027-01-02 without Windows: all its C# compiles against the real packages
  and its XAML has no wrong name (`64c5186`). Not seen: the real XAML compiler, the
  installer and everything at run time.
- [ ] MAC-6 (low): an edited copy has no XMP data and no maker notes. Maker notes
  are left out on purpose, they hold positions in the old file.
- [ ] MAC-9 (low), smaller gaps to Windows: wording of some errors; the core and the
  Mac app each keep a copy of an original until the limit or Clear Cache removes it.
- [ ] MAC-10 (low): no test for a Command click on a cell that AppKit took for
  selected, because a test cannot set `NSApp.currentEvent`.
- [ ] MAC-13 (low): the rules behind `RootView` are tested, but not that the view uses
  them here: a confirmed delete asks `OpenPhoto`, Sign Out and the sidebar call
  `closeUnlessItAsks`, the sync timer runs, Quit knows the kept editors, Save a Copy
  gets the cache of originals. Texts on screen are tested as values only. Also no UI
  test for the album dialogs, the banner and the folder panel.
- [ ] MAC-17 (low): a Refresh or an undo in one space waits while the other space
  is imported, which can take long the first time. The core allows one at a time.

Found in the second round of 2027-01-02:

- [ ] AV-12 (medium, touches delete, found by reading): another NAS that answers
  at the same address with the same user name gets the old rows once its
  certificate is approved. Item ids are per NAS, so a delete could hit another
  photo. Covered by the plan `documentation/plans/2027-01-02-account-identity-by-nas.md`
  (also AV-5), which first needs six facts from the real NAS and two decisions.
- [ ] CORE-1 (low): a sign out that could not clear the index reads as "the NAS did
  not confirm" on the Mac and is dropped on Windows and Linux. The core repeats the
  clear at the next start and sign in. Needs its own error, together with REV-F5 and
  the outdated doc comment of `sign_out`, in one change of the bindings.
- [ ] CORE-3 (low): a sign in right after a sign out during a sync can wait up to 15
  seconds and then say that the store is busy.
- [ ] CORE-4 (low): clearing the files of the old account runs after the NAS accepted
  the next sign in, so when it fails the one time code is used up. On Windows a cached
  file that a program holds open (a video player) makes it fail until that program lets
  go; the app should say so clearly. Not tried on Windows.
- [ ] MAC-25 (low): a zoom step of the grid gets slow with the number of DAYS that
  have photos, not with the number of photos: 3 ms for 1 day, about 14 ms for 2,500
  and about 95 ms for 8,000 (100,000 photos, optimized, empty tiles). The time is
  spent in the flow layout of AppKit. Scrolling stays under 1 ms. A layout of our own
  takes 3 ms but loses the pinned header container and changes the lists of VoiceOver,
  so it was not built. No help: a fixed header size, headers that are not pinned, an
  invalidation that keeps the header sizes. The compositional layout is slower (178 ms
  for 2,500 days, 1,202 ms for 8,000) and slows down scrolling too. Look again when a
  real library has more than about 3,000 days. Select All takes about 0.4 s there, and
  the ids of all photos are known after 2.4 s, in the background (debug build, fake core).
- [ ] NET-5 (low, Windows and Linux): when the app is killed while it saves a copy, a
  hidden `.part` file can stay in the user's folder, or an empty file with the real name.
  Nothing removes them. Not tested: a real kill, a full disk, and a move that fails after
  the name was taken.
- [ ] MAC-28 (low): not known from the real NAS: whether the size of a Live Photo is the
  still or both files. If both, Save a Copy downloads such a photo again each time.
- [ ] MAC-29 (low, waits for MAC-28): a drag and the viewer take a cached original also
  when its size is wrong, which only damage from outside causes. `expectedSize` as in
  Save a Copy helps, but not before the size of Live Photos is known: else each of them
  is downloaded again, and fails offline. Clear Cache helps until then.
- [ ] MAC-30 (low, found by reading): the title can say "Filtered" over a list without a
  filter when the sidebar changes while the filter loads (`activeFilter` in `RootView`).
- [ ] MAC-31 (low): the About windows name old versions of `SYNO.Foto.Browse.Item`. The core
  asks for 2, 4 and 7.
- [ ] MAC-32 (low): small points of the viewer and the editor. The viewer keys do nothing while
  the search field keeps the focus, until the field lets go and the viewer updates. A
  square crop can be one pixel off when the long side is over 8192 pixels. Retry on a
  broken video reads the same cached file again. Clear Cache in the moment between
  finding a video and opening it removes the file; Try Again helps. Not checked: whether
  Clear Cache can disturb a video that plays. `PhotoEditorView.init(asset:)` can go if nobody uses it.
- [ ] MAC-34 (low, text only): when a filtered Select All is refused because a sync runs
  (`76763f2`), the app says that the list changed. Better: "A sync is running, so nothing
  was done. Wait until the sync is done, then select again." `ActionStatus.load` needs a
  message that `RootView` can set while `client.indexWatch.mark` is nil.
- [ ] MAC-33 (after 1.1.0): swipe between photos in the viewer and the larger info panel are
  written and wait in the scratch folder of the session (stages `s6` and `s7`). Their
  tests were not seen failing. Also missing: a dial to straighten a photo.
- [ ] MAC-35 (low, core and all apps): Cancel frees the app at once, but the request to
  the NAS runs on, because the generated Swift code does not pass a cancel to Rust. To
  stop it: an exported `CancelToken` with `cancel()`, an optional argument of the long
  reads such as `download_original`, a `select!` around the request, a new
  `CoreError::Cancelled`, and the partial file removed. Reads only: after a delete, an
  upload or an album change that was cut off, nobody knows what the NAS did.
- [ ] MAC-36 (low): at the smallest tile size the length of a video over an hour is cut
  off in the grid ("1:...").
- [ ] TEST-4 (low): three drag tests in `PhotoDragExportTests.swift` expect success and use
  the default alert, so a real fault there would stop the whole run instead of failing one
  test. 12 loops `for ... where` in six Mac test files do not stop early; use `waitUntil`.
- [ ] TEST-5 (low): `prepareForReuseDropsStaleLoadThatResolvesAfterReuse` waits a fixed 60 ms
  and failed once on a busy Mac. The Mac tests still write `.tests.<pid>` items to the real
  Keychain, because `AuthStateMachine` has no store that a test can replace.
- [ ] CORE-5 (low): the name of a downloaded original in the core does not hold the
  space. The Mac cache has it in its own key. Cleaner in the core for all three.
- [ ] ACC-3 (low, Mac, found by reading): Undo does not check the account again after it
  read the recycle bin (`DeleteController.swift`). Somebody would have to sign out and in
  during that read. At worst a file that the next person deleted comes back.
- [ ] ACC-4 (low, core, run): a sign out during a sign in leaves a local index without an
  owner, and each sync then fails until the next sign in or start. No way to do that from
  the windows is known.
- [ ] ACC-5 (hardening, core, run): writing `index-clear-due` follows a symbolic link of
  that name and empties its target. Somebody must first plant it in the folder of the app.
- [ ] NET-1 (low, Windows and Linux, found by reading): after an undo that fails half
  way, a photo that did come back stays hidden in an open map marker until the map is
  opened again. In the same way an open marker does not get back a photo that one sync
  missed until it is opened again. Not known: whether the NAS gives a restored photo its
  old id.
- [ ] NET-2 (low, same): after a delete the NAS did not answer, the sync that follows
  can be one that started before the delete. The grid is right after the next sync.
- [ ] NET-3 (low, same): the title of a map marker keeps its old count after some
  photos left. The status line is right.
- [ ] NET-4 (low): not testable without a Windows PC: a sign out while the save window
  is open (the pickers cannot be replaced by a test there), the focus taken from an
  open menu, and the Windows half of the drag fix in `d97596a`.
- [ ] MAC-27 (medium, touches delete, found by reading): in an album or a search, which
  are read live from the NAS, a Shift range over rows that were never loaded takes
  whatever the NAS has at those places later. The library itself is safe since `76763f2`,
  but `IndexWatch` cannot see a change on the NAS. Refusing every place without a known
  photo (`resolve` in `WindowedDataSource`) is safe, but then the rows of the range have
  to be read before the user acts.
- [ ] MAC-26 (decision for Sahil): signing in again by itself after a session expired
  needs the password, which is not stored. The device token only replaces the code.
  Options: leave it, the form asks for the password and no code (running assumption);
  keep the password in memory until Quit or Sign Out, which does not help at launch; or
  store it in the Keychain of this Mac with an own opt in, and remove it at Sign Out. It
  opens the whole NAS account. With the last two: one try per expiry, then the form.

## 2026-12-31: Linux app 1.0.0

Built and tested (`Fixed.md`), a `.deb` and a `.rpm` in `build/linux/out` only,
not published.
Developer guide: `documentation/developer/`. Open:

- [ ] LNX-2 (low): no Flatpak and no AppImage. The `.rpm` is not signed, so
  `rpm -K` says so and `dnf` warns when it installs the file.
- [ ] LNX-3: Linux on ARM.
- [ ] LNX-4 (low): with libheif before 1.19 (Ubuntu 22.04 and 24.04, Debian 12)
  a HEIC whose header lies about its size is decoded before the app notices. The
  side of a picture is limited to 20,000 there.
- [ ] LNX-5 (low): dragging photos out is tested on X11 with openbox only.
  Nobody tried it on Wayland or into the file manager of a real desktop.
- [ ] LNX-6 (low): when the keyring asks for its password longer than two
  minutes, the app gives up but the question stays open, and a late answer still
  finishes the call. Cancelling it crashed GNOME Keyring 40.
- [ ] LNX-7 (low, remainder): HDR photos (PQ and HLG) are shown without
  conversion, so their colours can look wrong. Display P3 and BT.2020 are right.
- [ ] ALB-2 (low): not measured on the real NAS: `set_favorite` with
  `favorite=false`, and adding a photo that is in the album already (the apps
  say "1 item added" then too).
- [ ] ALB-4 (low): shared and smart albums cannot be changed in the apps, on
  purpose: a shared one would show the photos to other people. Drag to an album
  is missing.
- [ ] ALB-7 (low): when a change of an album fails half way, the count says
  "about" the old number until the list is loaded to its end. On purpose, because
  nobody knows which photos left.

## 2026-12-31: Windows app 1.0.0

Built and tested on the Windows machine (`Fixed.md`). Live versions: Windows
1.0.0, installer in `build/windows` only, not published. Open:

- [ ] WIN-7 (low): the map has outlines and city names, no streets. Street
  tiles would send places of photos to a map service, so that is Sahil's call.
- [ ] WIN-10: buy a signing certificate or stay with the self signed one. Facts
  and prices: `documentation/plans/2026-12-31-proper-signing-certificate.md`.
- [ ] WIN-13 (low): rustls marks `ring`, the cryptography behind the TLS
  connections, as deprecated because it has no post-quantum key exchange. Moving
  to aws-lc-rs needs a C toolchain (and NASM on Windows) on the build machines.
  Until then `crypto_provider` in `transport.rs` allows it on purpose.
- [ ] WIN-14 (low): `basic-toml`, a build tool of UniFFI, is no longer
  maintained (RUSTSEC-2026-0374). No fix exists; it goes with a newer UniFFI.
- [ ] VC-5a (low): the startup sweep leaves the temp files of builds from before
  `f884666` (2026-07-24, `syno-orig-<id>-<cache_key>`), because that name is too
  general to delete safely.

## 2026-11-27: open items after closing VF and AV

VF-2 to VF-12, AV-7, AV-8, AV-9, AV-11 and the script
part of REV-F6 are closed (`Fixed.md`), each checked by an independent
falsification run. Left open, or found by those checks (found by reading
unless stated):

- [ ] VF-1 (remainder): the view hookups of `9fad604`, `fdf4855`, `835e183`
  and `465d445` go through tested seams now (`c4494b0`), but the views
  themselves are still not driven. `ViewWiringGuardTests` checks the view
  source text for the seam call, so a comment holding that text would pass
  it. The stale guard right after `setSearch` cannot be tested: `setSearch`
  has no suspension point. Needs a UI test.
- [ ] VC-6 (decision): `synology_api::list_items` (strict) has no caller
  outside tests since the crawl moved to `list_items_page`. Remove it or keep
  it as public API. Running assumption: keep.

## 2026-11-26: full-repo review, release build break, Windows core check

Dispatch state and owned paths are in `tasks.md`.

- [ ] BUILD-2: the same strip defect also leaves the release
  `libphotoscore.dylib` (the `cdylib` output) unloadable on macOS 27
  (`dlopen`: mis-aligned LINKEDIT string pool). Nothing loads it today (the app
  links the static `libphotoscore.a`), so it is only recorded here. If anything
  ever needs the dylib on macOS, set `strip = false` for the whole release
  profile and measure the app size change first.
- [ ] REV-2026-11 (open remainder): the review reported 72 findings against
  `1c2c107`. Those below are open, the others are in `Fixed.md` or VF-1. Reports
  with evidence and suggested fixes:
  `documentation/reviews/2026-11-26-full-repo-review/` (finding IDs match).
  - [ ] R5-15 (low): Tests that do not test the delete wiring, and tests that encode the defects above.
- [ ] REV-F1 (remainder): a session that expires during use leads back to the
  sign in form on the Mac now (`87bd543`), but nothing signs in again by itself.
  The saved device token is not enough for that, see MAC-26.
- [ ] REV-F3: after `25fac1e` a live grid (search, collection, server filter)
  holds one spare trailing cell while more pages may follow. When the result
  count is an exact multiple of the page size the blank cell shows briefly and
  Select All counts it. Not seen in the running app. Alternative: an explicit
  unknown-total mode.
- [ ] REV-F5: a sync refused because its session belongs to the previous
  account (`07c86b4`) shows the right reason, but with "Local storage problem" in
  front. A better one needs a new error in the bindings, so also in Swift: do it
  on the Mac.
- [ ] REV-F7: none of the Mac app fixes (13 commits covering 16 IDs) of 2026-11-26 has been exercised in
  the running app or against the real NAS, only through unit tests. The UI test
  target was not run. A switch of account or NAS, and the first launch after
  this update, now clear the local index and run a fresh crawl.
- [ ] REV-F8 (decision for Sahil): when the recycle bin status is Unknown (a
  non admin account cannot read the setting) a delete still goes ahead after
  the Mac app's "may be permanent" confirmation. The core refuses only
  Disabled (`8ab1b83`). Options: keep, refuse Unknown too (non admin accounts
  could then not delete), or add an explicit "confirmed permanent" flag to the
  FFI. Running assumption: keep.
- [ ] AV-2026-11: adversarial review of the core fixes, open items. Detail,
  locations and suggested tests are in
  `documentation/reviews/2026-11-26-full-repo-review/fixes/av-core-diff.md`.
  AV-1, AV-7, AV-8, AV-9, AV-11 and AV-10 are fixed (`Fixed.md`; AV-10 (`78772e6`, it was a
  was a regression from `80d4210`, not pre-existing); AV-2 (REV-F2) is fixed (`19db399`). All below were found by reading,
  none reproduced by execution.
  - [ ] AV-3 (medium, touches delete): a Shared space delete checks the user
    home recycle bin setting, not the photo share's own. Shared space is off on
    this NAS (error 801), so it cannot be measured here.
  - [ ] AV-5 (medium): the account identity includes the host, so moving between
    the LAN address and the Tailscale name clears the index and thumbnails and
    forces a full crawl each time. Fix: bind to a NAS id (serial or pinned
    certificate) plus the user.
  - [ ] AV-6 (medium to low, part of SYNC-1): the sweep confirmation needs two
    identical listings, so it never confirms while a phone keeps uploading, and
    a stable truncated listing is confirmed on the second Refresh.
- [ ] SYNC-1 (decision for Sahil): since `05240b6` a reconcile never applies an
  EMPTY server listing as deletions, and applies a drop of more than 20 percent
  of a space with 100 or more rows only when the same listing comes back twice
  in a row. Consequence: a library emptied on purpose on the NAS keeps its rows
  in the local index. Options: keep it, apply an empty listing on the second
  identical one, or add a "rebuild local index" action in the app. Running
  assumption: keep it (the conservative choice).
- [ ] WIN-2: the winget branch of `scripts/windows/setup.ps1` that installs the
  Visual Studio Build Tools has never run. Exercise it on a Windows machine
  without Visual Studio.
- [ ] WIN-3: the cross check prerequisites live only in the agent sandbox cache
  on this Mac (`~/.cache/claude-sandbox`: a second rustup home with the
  `x86_64-pc-windows-msvc` rust-std, and cargo-xwin 0.24.2 rebuilt to verify TLS
  against the bundled Mozilla roots because the macOS trust service is not
  reachable from the sandbox). For a normal terminal run:
  `rustup target add x86_64-pc-windows-msvc` and
  `cargo install --locked cargo-xwin`. Homebrew `llvm` was installed system
  wide on 2026-11-26; the check also passed without it on PATH.
- [ ] HOUSEKEEPING-1: this Mac's checkout had sat 57 commits behind
  `origin/main` since 2026-07-26. Leftovers of the old layout are still on disk
  and untracked: `app/`, `PhotosCore.xcframework/`, `dist/` (holds
  `MySynologyPhotos-1.0.1.dmg`). Delete them by hand once nothing in them is
  wanted.

## 2026-10-16: after the platform layout restructure

Layout is now `core/`, `platforms/macos`, `platforms/windows`, `build/`, `scripts/{shared,macos,windows,ci}`.
`scripts/ci/ci.sh all` is the local gate (measured 2026-11-26: Rust 449/0/1, Swift 518/0/0).

- [ ] `.github/workflows/ci.yml` (manual, `stable` only) is untested; the Xcode on `macos-latest` may be older than the macOS 26 deployment target. Creating `stable` is Sahil's call.

## In progress

- [ ] Polished viewer: video drag-export and streaming are untested against a real video asset on the live NAS. Per-asset location in the info panel is still open (`Place`/Geocoding is a collection concept, not a field on `Asset`).

## Viewer + browsing enhancements (feedback 2026-07-25)

Done this session (see `Fixed.md`): media enrichment, `.MOV`/live video playback,
richer info panel (EXIF/rating/description/video metadata), click-drag pan,
timeline date-section headers + date scrubber, and Quick Filter (file type / date
/ rating). Remaining:

- [ ] NAS-W1 share link of an album. The calls are known now (measured
  2026-12-31): `SYNO.Foto.Sharing.Passphrase` v1 `set_shared` with
  `policy="album"` (with the quotes), `album_id` and `enabled=true` or `false`
  answers `{passphrase, sharing_link}`; a new share is `private`.
  `SYNO.Foto.Browse.Album get` v4 with `additional=["sharing_info"]` reads it.
  Password and expiry (`update`) were not tried. Publishing photos needs a clear
  question in the app first.
- [ ] NAS-W2 (decision): rating and description. `SYNO.Foto.Browse.Item` v7
  `set` works, but writes into the photo's own FILE, so it breaks "never change
  an original": do not use it without a decision by Sahil.
- [ ] Favorites in the Quick Filter: possible since `list_with_filter` v7 is
  known, on the server only, like People.

## Needs visual confirmation (feedback 2026-07-26)

- [ ] Map cluster grid scroll: fixed with `relayoutAfterRemount` (`b39f6aa`) but
  the root cause (grid scroll geometry stuck after the MKMapView teardown on the
  map->cluster transition) is a GUI-layout timing issue not reproducible without
  the running app. If it still cannot scroll, the alternative cause is the
  MKMapView lingering in the responder chain and eating scroll-wheel events;
  next step would be to confirm the map view is fully removed when the cluster
  grid shows (or force it), and/or add an NSViewController appearance hook that
  re-tiles the scroll view.

## Map view (DONE 2026-07-26)

Shipped (see `Fixed.md`): per-asset GPS in the core (schema v4, re-crawl),
`MKMapView` clustering Map destination, and tapping a cluster/pin opens those
photos in the REAL library grid (fixed data source) with full select/delete/
viewer/context-menu reuse. Remaining polish:
- [ ] Optional: thumbnails on map pins (currently marker pins); address/city
  labels on section headers and the info panel (`additional=["address"]`).

## UI/UX parity with Apple Photos (adversarial review 2026-07-26)

Full report: `documentation/reviews/2026-07-26-ux-adversarial-review.md`.
Prioritized below. The first quick-wins batch (menu bar, context menus, native
toolbar, circular People tiles, hidden Subjects; review #1-#5) shipped
2026-07-26, see `Fixed.md`. Remaining quick wins:

- [ ] Consolidate the two Filter buttons (Quick vs Search) into one; drop the
  non-functional Search facet browser (review #6).

Medium:
- [ ] Detail filmstrip + trackpad swipe/scroll paging (review #11).
- [ ] Grid->detail zoom transition (matchedGeometry) instead of opacity fade
  (review #12).
- [ ] Section headers carry a location line + select-whole-section (pairs with
  Map/geocoding) (review #14).
- [ ] Appearance-adaptive info panel (or `.popover`) with a mini-map (review #16).
- [ ] Straighten dial in the crop tool (review #17). Flip is in (`72141a3`).
- [ ] Dynamic Type in the AppKit header/scrubber (review #18).
- [ ] Press-and-hold Live Photo playback; grid hover-scrub (review #15).
- [ ] Inline Favorite/rating and Share/export once the write API lands
  (review #9, #10, gated on mutations).

Bigger bets:
- [ ] Years / Months / Days / All Photos browsing with the pinch transition
  (review #19); aspect-ratio mosaic layout (review #20).
- [ ] Albums create/organize + drag-to-album (review #21; also Phase 2 below).
- [ ] Import/upload UI for migrating off iCloud (review #24).
- [ ] Duplicates detection (review #23); Memories/For You (review #22); People
  naming/merge, captions, batch adjust, slideshow (review #25).

## Distribution

- Installer builds two ways (both call the shared `dmg-from-app.sh`, see
  `Fixed.md`): CLI `make dmg`, or the Xcode `Installer` scheme (Build it).
- [ ] The app is Apple-Development signed, not notarized, so other Macs need a
  right-click -> Open the first time. For real distribution: get a "Developer ID
  Application" cert, build the dmg with `CODE_SIGN_IDENTITY="Developer ID
  Application: ..."`, then notarize with `xcrun notarytool submit ... --wait`
  and `xcrun stapler staple` the dmg. The scripts already accept the signing env
  overrides; only the notarytool step needs adding.

## Build infra

- [ ] xcodegen and `xcresulttool` must run outside the agent sandbox (temp file writes); regenerating the project from a sandboxed worker fails.

## Security (before real use)

- [ ] HIGH, owner, before anything else: change the DSM password. The old one is readable in
  the public history of this repo (an old `TODO.md`, also in the tag v1.0.2), as is the
  real name of the NAS. Changing it is what helps; a rewrite of the history does not
  reach copies that others made.
- [ ] REL-2 (known limit, found by reading): version 1.0.2 opens the index of 1.1.0 without
  a warning and ignores its owner and a pending clear. Another account there, then an
  upgrade again, can mix two accounts. The release notes say: sign out before going back.
- [ ] Switch the app from the main DSM account to a dedicated least-privilege `photosclient` user (Photos-only). Main account used during dev only. Steps in `documentation/phase0-probe-results.md`.

## Empirical NAS probes

- [ ] NAS-P1 (low): the list of a subject with photos in it was never seen,
  because the NAS has found no subjects. `concept_id` is a checked filter, so it
  should work. Look at one subject when there is one.

## Phase 2: manage (own plan)

- [ ] Drag photos to an album (see ALB-4). The rest of the album work is done on all three.
- [ ] Search filter facets (`SYNO.Foto.Search.Filter`): confirmed present and working (camera, geocoding, time buckets, folder_filter, etc.) but deferred this pass; plain keyword search shipped instead (see `Fixed.md`).
- [ ] Favoriting/naming mutations: naming a person, and creating or editing tags are still not implemented. The calls: `Browse.Item` v7 `add_tag` and `remove_tag`, `GeneralTag` v2 `create`, `Person` v1 `set` (names from the NAS's own web page, not tried).
- [ ] Plan: `documentation/plans/2026-07-25-phase2-manage-implementation.md`.

## Phase 3+

- [ ] QuickConnect / DDNS remote access.
