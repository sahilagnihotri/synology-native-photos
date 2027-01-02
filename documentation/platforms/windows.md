# Windows app

A WinUI 3 app in C# with the features of the Mac app: library and Shared Space,
viewer, video, delete with undo and Recently Deleted, albums, people, places,
subjects, tags, favorites, search, filters, map and the editor. Albums
and favorites can be changed in the personal space, not in shared or smart
albums. The [table of the README](../../README.md#what-it-can-do) compares the
three apps. Design and decisions:
`documentation/plans/done/2026-12-31-windows-app.md`.

Different from the Mac app on purpose:

- The map is drawn from outlines on the PC and shows no streets, so no map
  service learns where photos were taken (WIN-7).
- No "skip certificate check". A certificate the PC does not know is shown with
  its fingerprint and approved once.

## Keys

| Keys | What they do |
|---|---|
| Ctrl and plus or minus | larger or smaller thumbnails; zoom in the viewer |
| Ctrl+Z | undo the last delete |
| Ctrl+B | show or hide the sidebar |
| Delete | delete the selected photos or the open one, after a question |
| Arrows, Page Up, Page Down, Home, End in the grid | move the selection |
| Enter or Space in the grid | open the photo |
| Ctrl+A, Esc in the grid | select all, select none |
| I in the viewer | show or hide the details |
| Left and right in the viewer | previous and next photo |
| Plus and minus in the viewer | zoom |
| Esc in the viewer | back to the grid |
| Space in the viewer | back to the grid. For a video: play or pause |
| Arrows, plus and minus on the map | move and zoom |
| N, then Enter on the map | next marker, open it |
| Arrows in the editor | move the crop frame or corner that has the focus |

## Saved copies

"Save a copy" asks for a file name for one photo, and for a folder for several.
In a folder nothing is replaced: a second file becomes "name (2)". A copy gets
its name only when it is complete. When the app is killed meanwhile, a hidden
`.part` file or an empty file can stay behind. Up to 100 items can be dragged
out at a time.

## Install

Run `MySynologyPhotos-Setup-<version>.exe` on Windows 10 (version 2004) or
later, 64 bit. It installs for the current user, asks for no administrator and
brings everything it needs. Run a newer one to update; the sign in stays.

The installer is signed with a self signed certificate, so Windows does not
know the publisher. A file that came from the internet or a chat shows "Windows
protected your PC": choose More info, then Run anyway. A PC with Smart App
Control turned on refuses the app; only a bought certificate helps there, see
`documentation/plans/2026-12-31-proper-signing-certificate.md`.

### Optional: trust the certificate on your own PC

Then Windows shows the signature as valid. It does not remove the "protected
your PC" page. The certificate cannot issue others, so this trusts files signed
with this one key and nothing else. In PowerShell as administrator, with the
`MySynologyPhotos.cer` that the build puts in `build\windows`:

    Import-Certificate MySynologyPhotos.cer -CertStoreLocation Cert:\LocalMachine\Root
    Import-Certificate MySynologyPhotos.cer -CertStoreLocation Cert:\LocalMachine\TrustedPublisher

### What it keeps on the PC

- Sign in, device trust and the approved certificate: Windows Credential
  Manager, entries `MySynologyPhotos/...`
- Index, thumbnails and opened originals: `%LOCALAPPDATA%\MySynologyPhotos`

Signing out removes the session, the index, the thumbnails and the originals. The
approved certificate and the device trust stay: the password
alone, without a two-factor code, is then enough to sign in on this PC. Signing
in once without "Keep me signed in on this PC" removes it. The uninstaller asks whether to
remove all of it, and it wants the app closed first. The photos on the NAS are
not touched. "Open in default app" and a drag to another program hand out a read
only copy, because the copy is removed at the next start and changes to it would
be lost.

The license texts of the libraries are in the folder `licenses` of the
installation, and Settings opens them.

## Build

`pwsh scripts/windows/setup.ps1` installs the tools. Then:

| Script in `scripts/windows` | What it does |
|---|---|
| `build-core.ps1` | `photoscore.dll` and the C# bindings |
| `build-app.ps1` | the app, Release by default |
| `installer.ps1` | the signed setup program in `build/windows` |
| `licenses.ps1` | the license texts; stops when a library has none |
| `cert.ps1` | finds or creates the signing certificate |
| `sign.ps1` | the only place that signs |

The certificate is created on first use and lives in the Windows certificate
store of the build user. Its key cannot be exported, so another build PC makes
its own. It is valid for five years, and signatures carry a timestamp, so they
stay good after that. To sign with a bought certificate, set
`MSP_SIGN_THUMBPRINT` to its thumbprint; nothing else changes.

The version is `<Version>` in `MySynologyPhotos.App.csproj`.

## Test

| Command | What it covers |
|---|---|
| `pwsh scripts/ci/ci.ps1 all` | the local gate: core, bindings, app tests, UI test |
| `scripts/windows/test-app.ps1` | the logic, in Debug and Release |
| `scripts/windows/test-ui.ps1` | drives the real app with a sample library |
| `scripts/windows/test-input.ps1` | the same with a real mouse and keyboard; waits until nobody uses the PC and stops when somebody does |
| `scripts/windows/test-installer.ps1` | installs, updates and uninstalls. Stops if the app is in use on this PC |

A Debug build started with the argument `demo` shows a made up library of
20,000 photos without a NAS. Any password signs in; the code is 123456.

WinUI draws nothing while the screen is off. A screenshot from a sleeping PC is
blank even when the app is fine.

Before a release, also run `scripts/shared/audit-deps.sh` in Git Bash. It checks
the libraries of both apps against the lists of known security problems.

Without a Windows PC, two scripts find compile errors:

| Command | What it checks |
|---|---|
| `scripts/windows/check-core.sh` | the core, from a Mac. Needs `cargo-xwin` |
| `scripts/windows/check-app.sh` | the C# of the app and its tests, and names, values and event handlers in the XAML, from a Mac or Linux. Needs Docker |

`check-app.sh` runs nothing. It cannot see `x:Bind`, packaging, the installer, or
what only the real XAML compiler finds. So build and test on Windows before a release.
