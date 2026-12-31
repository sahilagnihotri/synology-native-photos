# TODO — synology-native-photos

Only pending work. Completed items live in `Fixed.md`. Live scratch progress in `.superpowers/sdd/progress.md` (gitignored).

Last Updated: 2027-01-01 (albums and favorites can be changed in the Windows and Linux apps; packages: installer in `build/windows`, `.deb` and `.rpm` in `build/linux/out`. Mac gates owed, see WIN-4)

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
- [ ] LNX-7 (low): HEIC colours given only as nclx (no ICC profile) are treated
  as sRGB.
- [ ] LNX-8 (low): Fedora without RPM Fusion has no HEVC decoder. HEIC photos
  should then show the preview of the NAS (read in the code, not run), and HEVC
  videos do not play. `documentation/platforms/linux.md` names the two packages.
- [ ] LNX-9 (low): every `scripts/linux/docker.sh` run downloads the pinned Rust
  again, because the image has only the stable one.
- [ ] ALB-1: the Mac app cannot change albums or favorites yet. The core and the
  Swift bindings have the calls (`6c123bf`), see section 5 of
  `documentation/developer/core.md`.
- [ ] ALB-2 (low): not measured on the real NAS: `set_favorite` with
  `favorite=false`, and adding a photo that is in the album already (the apps
  say "1 item added" then too).
- [ ] ALB-3 (low): the NAS gives no total for an album, so after a removal from
  one with more than 200 photos the count is too high until the last page loads.
- [ ] ALB-4 (low): shared and smart albums cannot be changed in the apps, on
  purpose: a shared one would show the photos to other people. Drag to an album
  is missing.
- [ ] ALB-5 (low): after a click opened an album nothing has the keyboard on
  Linux, so Ctrl+A works only after a click in the grid. The grid cannot simply
  take it, because the same code runs while somebody types in the search box.
- [ ] ALB-6 (low): the check of the recycle bin before a delete, and loading many
  selected photos before the album dialog, show no progress on Windows. Linux
  does. Not tested on Windows: a list that got photos while some are selected.
- [ ] TEST-1 (low): the real window test on Linux does not cover albums and
  favorites, only the headless screen tests do. The UI test on Windows stops now
  and then at a menu when the PC is busy; Windows closes menus when the focus
  moves.
- [ ] CORE-3 (low): a download over plain http without a length that is cut off
  looks complete. Over TLS, which the apps always use, it is an error.
- [ ] MAC-1: on the Mac nothing calls `forgetPin`, so after the certificate of
  the NAS changes its file has to be deleted by hand. Found by reading. Unused
  too: `markExpired`, `PathMonitor`, `HostSelector`, `PhotoGridScreen`.
- [ ] REPO-1: `CLAUDE.md` and a comment in `KeychainSID.swift` name the address
  of the NAS, and the repository is public. Sahil decides whether to replace it
  with a placeholder. The history keeps it in any case.

## 2026-12-31: Windows app 1.0.0

Built and tested on the Windows machine (`Fixed.md`). Live versions: Windows
1.0.0, installer in `build/windows` only, not published. Open:

- [ ] WIN-4: run `scripts/ci/ci.sh all` on the Mac. `3e0284e` and `884f6cf`
  touched the shared core with the new behaviour behind `#[cfg(windows)]`.
  `7439931` changes the shared sync for both apps: a changed photo is updated in
  the index also when the NAS sends no version for it. The Mac build and the
  Swift tests cannot run on Windows. Since then also: the core items REV-F2a,
  VC-4, VC-5 and VF-2, the library updates with SQLite 3.46.0 to 3.55.0,
  and the copyright line in `project.yml` and the Xcode project.
  Swift changed on Windows without a compiler (`bb64f77`, `928e238`, `818ea65`):
  look at the info panel's date, both date filters, Favorites, Subjects (back
  in the sidebar), the album badges and the note in Recently Deleted. `cb0caa0`
  adds the reason when a collection, search or filter cannot load, and new
  thumbnails for photos changed in place (`refreshVisibleCells`, no test).
  The Swift files without a user interface were compiled and tested with Swift
  6.4 for Linux and the real core: 226 of 226 tests pass. The SwiftUI and AppKit
  files were only parsed. `644faa6` adds `endSession` to the core and the Swift
  bindings; the Mac app does not call it. `bb928b0` names
  the device per system in the core, the Mac name should be as before.
  `d939b6c` and `a8f4f27` change the shared core once more: reading while a sync
  runs, sign in while a sync is busy, time limits, and downloads written straight
  to disk. `6c123bf` adds the album and favorite calls to the Swift bindings.
  Try on the Mac: browse during a Refresh, open a large video, sign out and in.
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
  `1c2c107`. 53 are fixed (counting R6-4), most with a test that failed first; the
  exceptions are in `Fixed.md` and VF-1.
  The 19 below were not fixed in this pass. Reports with evidence and suggested
  fixes: `documentation/reviews/2026-11-26-full-repo-review/` (finding IDs match).
  - [ ] R1-12 (low): Most mock tests do not assert the session or the parameters actually sent.
  - [ ] R2-9 (medium): the Mac app downloads an original again each time it plays a video. The part about memory is fixed in the core (`d939b6c`).
  - [ ] R3-8 (low): reconcile loads the entire library into memory.
  - [ ] R3-9 (low): tests that cannot fail or pin the hazard.
  - [ ] R4-7 (medium): Downloaded originals stay in the system temp folder after sign-out and across launches. Partly done: originals now go to `<cache_dir>/originals`, emptied on sign out and on an account switch (`3478f2b`). Open: the cache still grows across launches while signed in.
  - [ ] R4-8 (medium): Session expiry during use never routes back to login (`markExpired` has no callers).
  - [ ] R4-9 (medium): Edited copy loses colour profile and metadata, and the decode path may upscale small originals.
  - [ ] R4-10 (medium): Sign-out leaves the local asset index of the previous account on disk and in the running core. Partly done: signing in as another account or NAS now clears the index (`5945810`, `0c3271c`). Open: Sign Out itself leaves the index on disk.
  - [ ] R4-13 (low): `OriginalImageCache` can delete or replace a file another task is about to decode.
  - [ ] R5-3 (high): No generation check in `loadWindow` or `schedulePageLoad`: a page fetched under an old snapshot of the data can land beside pages from a newer one,.
  - [ ] R5-8 (medium): Cmd-Z undo restores by filename and by the recycle entry's "deletedAt", which is the file mtime, so it can restore a different photo than the one j.
  - [ ] R5-10 (medium): `prefetchItemsAt` calls `loadWindow` directly, bypassing the loaded-page and in-flight dedupe, so every prefetch tick refetches a page and rebuilds.
  - [ ] R5-11 (medium): Delete resolves the selection by index against a data source that may already have switched under a still-visible old grid.
  - [ ] R5-13 (low): A failed count read replaces the library with "No photos", and a failed page read is invisible.
  - [ ] R5-14 (low): The periodic and activation sync clears the user's selection and shifts the photo shown in an open detail viewer.
  - [ ] R5-15 (low): Tests that do not test the delete wiring, and tests that encode the defects above.
  - [ ] R6-3 (low): 32 commit hashes in Fixed.md no longer exist. The list of 32 dead hashes is in `documentation/reviews/2026-11-26-full-repo-review/fixes/fd-scripts-docs.md`. They predate the author rewrite, and `Fixed.md` has no commit subjects to re-map them by.
- [ ] REV-F1: session expiry (DSM codes 106, 107, 119) now surfaces as an auth
  error (`e942def`), but nothing signs in again with the saved device token, and
  the app never routes back to login (same root as R4-8).
- [ ] REV-F3: after `25fac1e` a live grid (search, collection, server filter)
  holds one spare trailing cell while more pages may follow. When the result
  count is an exact multiple of the page size the blank cell shows briefly and
  Select All counts it. Not seen in the running app. Alternative: an explicit
  unknown-total mode.
- [ ] REV-F4: with several stored hosts or users, `loadMostRecentAccount` can
  pick an arbitrary stored session (login does not clear the others). Single
  account assumed.
- [ ] REV-F5: a sync refused because its session belongs to the previous
  account (`07c86b4`) returns a storage error, and the app shows its generic
  storage message for it.
- [ ] REV-F6 (remainder): `Fixed.md` records the old bundle ids
  `se.agnihotri.synologyphotos.*` (the project uses `se.agnihotri.mysynologyphotos`).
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

- [ ] Date scrubber drag-to-jump: read-only indicator shipped; add drag-to-jump
  (the prefix-sum geometry `GridDateSections`/`dayStart(forAbsolute:)` is in place).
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
- [ ] Unify grid selection visuals on the checkmark-circle badge already used in
  Recently Deleted (review #7).

Medium:
- [ ] Detail filmstrip + trackpad swipe/scroll paging (review #11).
- [ ] Grid->detail zoom transition (matchedGeometry) instead of opacity fade
  (review #12).
- [ ] Grid pinch-to-zoom, scroll-to-now / jump-to-top, Home/End; scrubber
  drag-to-jump (review #13, overlaps the scrubber follow-up below).
- [ ] Section headers carry a location line + select-whole-section (pairs with
  Map/geocoding) (review #14).
- [ ] Appearance-adaptive info panel (or `.popover`) with a mini-map (review #16).
- [ ] Crop aspect presets + straighten dial + flip (review #17).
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

- [ ] Three `var store` never mutated warnings in `CacheSettingsStoreTests.swift` (test only).
- [ ] xcodegen and `xcresulttool` must run outside the agent sandbox (temp file writes); regenerating the project from a sandboxed worker fails.

## Security (before real use)

- [ ] HIGH: change the DSM password. It was exposed in chat and committed in plain text to this PUBLIC repo in `db2a439` (removed from the file 2026-10-16, still in git history). Rotating it is the only fix.
- [ ] Switch the app from the main DSM account to a dedicated least-privilege `photosclient` user (Photos-only). Main account used during dev only. Steps in `documentation/phase0-probe-results.md`.
- [ ] Tailscale host and IP appear in tracked files (`CLAUDE.md`, docs, tests). The repo is PUBLIC; low risk, consider placeholders. The public `synology.me` name of the NAS, the employer and the data of one real photo were removed from the files in `68865f7`, `cb0caa0` and `58b88ad`, but stay in the git history.

## Empirical NAS probes

- [ ] NAS-P1 (low): the list of a subject with photos in it was never seen,
  because the NAS has found no subjects. `concept_id` is a checked filter, so it
  should work. Look at one subject when there is one.

## Phase 2: manage (own plan)

- [ ] Albums on the Mac: create, delete, add and remove photos, drag to album (ALB-1). Windows and Linux have all but the drag.
- [ ] Search filter facets (`SYNO.Foto.Search.Filter`): confirmed present and working (camera, geocoding, time buckets, folder_filter, etc.) but deferred this pass; plain keyword search shipped instead (see `Fixed.md`).
- [ ] Favoriting/naming mutations: toggling a favorite on the Mac (ALB-1), naming a person, and creating or editing tags are still not implemented. The calls: `Browse.Item` v7 `add_tag` and `remove_tag`, `GeneralTag` v2 `create`, `Person` v1 `set` (names from the NAS's own web page, not tried).
- [ ] Plan: `documentation/plans/2026-07-25-phase2-manage-implementation.md`.

## Phase 3+

- [ ] QuickConnect / DDNS remote access.
