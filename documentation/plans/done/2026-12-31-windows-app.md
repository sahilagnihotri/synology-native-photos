# Windows app and installer

> **Status:** DONE

Goal: a native Windows app with the features of the current Mac app, on the same
Rust core, plus a signed installer that needs no admin rights.

## Approaches considered

| Approach | Trade off | Verdict |
|---|---|---|
| WinUI 3 in C# with UniFFI C# bindings | Native look, good grid performance. Second UI language, third party binding generator. | Chosen (also the handover's recommendation) |
| Rust native UI (Slint, egui) | One language. Weaker image, video and accessibility support. | Rejected |
| Tauri | Fast to build. Not native, web grid at 100k photos. | Rejected |

Installer: Inno Setup, per user, instead of MSIX. Windows refuses an MSIX whose
certificate is not trusted by the machine; an exe installer signed with a self
signed certificate only shows a SmartScreen warning.

## Rule for shared code

A change goes into `core/` only when it is right for both platforms. Everything
else is `#[cfg(windows)]` or lives under `platforms/windows/`. The Mac app must
behave exactly as before.

## Layout

```
platforms/windows/
  src/MySynologyPhotos.Interop/   generated bindings (tracked) and photoscore.dll
  src/MySynologyPhotos.Core/      models and rules, no UI, fully unit tested
  src/MySynologyPhotos.App/       WinUI 3 app, unpackaged and self contained
  tests/MySynologyPhotos.Tests/   unit tests on a fake core, smoke test on the real DLL
  installer/                      Inno Setup script
scripts/windows/                  build-core, build-app, test-app, cert, sign, installer
```

## Decisions

- **Core calls** run on worker threads, also the synchronous ones. During a crawl
  local reads fail with "store busy"; the app retries them.
- **Grid**: own virtualized canvas. The layout arithmetic is a pure class.
- **Data source**: 200 row pages with a generation number, so a late page of an
  old source is dropped. A selection is resolved to photo ids when the user acts.
- **Sign in**: https only. The certificate is shown and approved before anything
  is sent, then pinned. There is no "skip certificate check" switch. A changed
  certificate is reported as a warning and needs a new approval.
- **Secrets**: Windows Credential Manager, current user, this machine only.
- **Delete**: the recycle bin status is read first. Off refuses, unknown warns,
  a failed check deletes nothing. Permanent delete only in Recently Deleted.
- **Undo** restores a file only when its name and size match exactly one entry in
  the recycle bin, and otherwise points to Recently Deleted.
- **Edit** uploads a new copy. When Windows cannot decode the original (HEIC
  without the codec), editing is refused rather than saving a small copy.
- **Map** is offline (Natural Earth outlines), so photo locations never leave the PC.
- **Signing** goes through `scripts/windows/sign.ps1` only, so a bought
  certificate replaces the self signed one in one place
  (`2026-12-31-proper-signing-certificate.md`).

## Milestones

M0 core green on Windows. M1 bindings, skeleton, smoke test. M2 sign in. M3
library, viewer, video, info. M4 delete and Recently Deleted. M5 albums, people,
places, tags, favorites, search, filters, map, edit. M6 installer. Then an
adversarial review of auth, delete and edit, and a run of the installed app.
