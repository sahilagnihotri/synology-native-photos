# macOS app

A native Mac app in SwiftUI and AppKit: library by day, personal and shared
space, viewer, video, delete with undo and Recently Deleted, albums, favorites,
people, places, subjects, tags, search, filters, map and the editor. The
[table of the README](../../README.md#what-it-can-do) compares the three apps.

## Install

You need macOS 26 or later and a Mac with Apple silicon. Open
`MySynologyPhotos-<version>.dmg` and drag the app to Applications.

The app is not notarized by Apple, so macOS blocks the first start on another
Mac. Try to open it once, then go to System Settings, Privacy & Security, and
choose Open Anyway next to the message about the app. A right click and Open is
no longer enough since macOS 15.

## Sign in

Enter the https address of your NAS, for example
`https://nas.example.ts.net:5001`, and your DSM account. The app shows the
fingerprint of the certificate of a new NAS once, and sends no name or password
before you approve it. If the certificate changes later, it asks again. A two
factor code is asked for when DSM wants one.

With Remember me the next start needs no sign in, and this Mac becomes a trusted
device: signing in again needs the password but no code. To take that back, sign
in once without Remember me, or remove the device in DSM.

"Skip certificate check" is insecure and off at every start. Leave it off.

## Use

Select photos and use the Photos menu, the toolbar or a right click: Save a
Copy, favorites, albums, Delete. Albums and favorites can be changed in the
personal space, not in shared or smart albums. Save a Copy asks for a folder and
never replaces a file there: a second one becomes "name (2)". Photos can also be
dragged to the Finder.

While the library is on screen the app looks for new photos by itself every two
and a half minutes. Refresh does it at once.

An edit (crop, rotate, flip) is saved as a new photo in the folder Edited. The
original stays as it is. If the NAS ends the session while you edit, sign in
again as the same user at the same address: the editor comes back with your
changes. Quitting loses them, and the app asks first.

| Keys in the grid | What they do |
|---|---|
| Arrows, with Shift | move, extend the selection |
| Space, Return or Command+Down | open the photo |
| Command+A, Esc | select all, select none |
| Delete | delete, after a question |
| Command+Z | undo the last delete |
| Home, End | scroll to the start or the end |
| Command and plus or minus, or a pinch | larger or smaller thumbnails |
| Control+Command+S | show or hide the sidebar |

| Keys in the viewer | What they do |
|---|---|
| Left, Right | previous and next photo |
| Space | back to the grid. For a video: play or pause |
| Esc or Command+Up | back to the grid |
| Plus, minus | zoom |
| Command+I | show or hide the details |
| Delete | delete, after a question |

While you type in the search field, the keys belong to the text.

## What it keeps on the Mac

- Sign in and device trust: the Keychain, on this Mac only
- Approved certificates and the index: `~/Library/Application Support/SynologyNativePhotos`
- Thumbnails and opened originals: `~/Library/Caches/SynologyNativePhotos`.
  Settings limits the originals, 4 GB at first, and has Clear Cache.

Signing out removes the session, the index, the thumbnails and the originals.
The approved certificates and the device trust stay. The photos on the NAS are
not touched.

## Known limits

- The map is Apple Maps, so Apple's map service is asked for the area on screen.
- No button takes back the approval of a certificate. Its file is in the folder
  `pins` beside the index.
- A video is downloaded completely before it plays.
- Going back to version 1.0.2: sign out first. The old version does not know whose
  index it opens (REL-2).
- An edited copy has no XMP data and no maker notes.

## Layout of the code

How the code works is on the [developer page](../developer/macos-app.md).

```
platforms/macos/
  project.yml                   xcodegen spec, the source of the Xcode project
  MySynologyPhotos.xcodeproj    generated from project.yml (tracked)
  MySynologyPhotos/             app sources
  MySynologyPhotosTests/        unit tests
  MySynologyPhotosUITests/      UI tests (only a smoke test so far)
  Generated/                    UniFFI Swift bindings and modulemap (tracked)
build/macos/
  PhotosCore.xcframework        static core lib plus headers (gitignored)
  Generated/GitVersion.swift    short git SHA for the About window (gitignored)
  dist/                         dmg installers (gitignored)
```

## Build

- Open `platforms/macos/MySynologyPhotos.xcodeproj` and build. The PhotosCore
  target's first build phase (`scripts/macos/xcodegen/ensure-xcframework.sh`)
  runs on every build and rebuilds the xcframework through `make xcframework`
  when it is missing or older than any Rust source, `Cargo.toml`, `Cargo.lock`,
  `uniffi.toml`, `rust-toolchain.toml`, `.cargo/config*` or the `Makefile`, or when a
  source file was added, removed or renamed under `core/`.
- Every build puts the license texts of the libraries into the app
  (`scripts/macos/licenses.sh`) and stops when a library has none.
- After editing `project.yml`, regenerate: `cd platforms/macos && xcodegen generate`,
  and commit both files.
- `make bindings` regenerates the Swift bindings into `platforms/macos/Generated/`.

## Test

```bash
scripts/test.sh macos                 # unit tests only
ADHOC_SIGN=1 scripts/test.sh macos    # ad hoc signing, for a shell without keychain access
scripts/ci/ci.sh macos                # the CI gate: counts read from the xcresult
```

Never run the UI test target unattended: it raises an automation prompt.

## Package

`make dmg` (or `scripts/macos/package/dmg.sh`) builds the Release app and writes
`build/macos/dist/MySynologyPhotos-<version>.dmg`, where the version is the built
app's `CFBundleShortVersionString` plus the short commit hash when HEAD is not on a
tag. A tree with uncommitted tracked changes is refused unless `DMG_ALLOW_DIRTY=1`. The Xcode `Installer` scheme
does the same through `scripts/macos/package/dmg-from-app.sh`. Packaging refuses
an app that is not signed with the expected team, and one that lets other programs
attach to it (`get-task-allow`), as a Debug build does.
