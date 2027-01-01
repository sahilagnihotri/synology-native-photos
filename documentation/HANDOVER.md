# Handover: synology-native-photos

On a new Mac, clone the repo, open Claude Code in it and say:
**"Read documentation/HANDOVER.md and carry on."** (On Windows use
`documentation/platforms/windows-handover.md` instead.) Nothing critical lives only in
chat: `CLAUDE.md` (rules), `TODO.md` (pending), `Fixed.md` (done, with hashes) and
`documentation/` hold the rest. Last refreshed 2027-01-01.

---

You are continuing work on **synology-native-photos**: native apps in the style of Apple Photos for a Synology NAS. Rust core in `core/`, the Mac app in `platforms/macos/` (Swift), the Windows app in `platforms/windows/` (WinUI 3), the Linux app in `platforms/linux/` (Avalonia). Read `CLAUDE.md` first; it is authoritative. Then `TLDR.md` for the state, `TODO.md` for what is open and `documentation/developer/` for how it works.

## Current state

- What was done and how it was tested is in `Fixed.md`.
- The shared core changed after the last build on a Mac. WIN-4 in `TODO.md` lists what changed and what to try.
- Mac bundle id `se.agnihotri.mysynologyphotos`, display name "MySynology Photos", unit test target `MySynologyPhotosTests`.
- Missing on the Mac only: changing albums and favorites (ALB-1). Missing everywhere: naming people, editing tags, share links, import and upload, QuickConnect.

## Tests

- Whole gate on the Mac: `scripts/ci/ci.sh all`. Run it before pushing. Windows and Linux: `documentation/developer/build-and-release.md`.
- Mac unit tests alone: `scripts/test.sh macos`. Use `ADHOC_SIGN=1 scripts/test.sh macos` in a shell that cannot see the login keychain. The UI test target triggers a System Events automation prompt.
- The xcframework rebuilds itself on an Xcode build when the core changed. `make xcframework` forces it.
- Falsify new tests: revert the fix, watch the test fail, restore.

## Real NAS probing workflow

Host `nas.example.ts.net` (a placeholder, the repo is public: ask Sahil for the real name), port `5001`, Personal space only (`SYNO.Foto.*`). Shared/`FotoTeam` returns error 801.

- The DSM account has 2FA, and an OTP lives about 30 seconds. On the FIRST probe of a session ask the user for ONE fresh OTP, log in with `enable_device_token=yes`, and save `sid`, `syno_token` and `device_token` to `$CLAUDE_JOB_DIR/tmp/syno_session.txt`. Later probes reuse the `sid`, and re-login with the saved `device_token` (no OTP) if it expired.
- Prefer reproducing through the app's real path (`PhotosCore.login -> probe_capabilities -> crawl_space -> fetch_assets -> thumbnail`) in a throwaway `core/photoscore/examples/*.rs`. Delete it afterwards, never commit it.
- Gotchas: state-reading calls need the `X-SYNO-TOKEN` header (else error 119). Thumbnails and downloads key on `unit_id` (from `additional.thumbnail.unit_id`), not the item id. `SYNO.Foto.Thumbnail` max version is 2. Browse list needs `additional=["thumbnail","resolution"]` for `cache_key` and `unit_id`. Browse.Item must be pinned to version 2 for the enriched `additional`.
- Destructive network calls are blocked under auto mode. Have the user run them from the prompt shell prefix, and back up the original first.
- Secrets hygiene: the session file is session only and never committed. The device token is revocable in DSM. The repo is public, so never write credentials into any tracked file.

## What to do next on the Mac

1. WIN-4: run the gate and try what changed.
2. ALB-1: albums and favorites in the Mac app. The core and the Swift bindings have the calls.
3. R4-8 and REV-F1: an expired session should lead back to the sign in.
4. Notarization, which needs a Developer ID certificate.

## How to work here

- Use subagents for independent work, with disjoint file sets. The app's RootView, Grid and Detail files are hot.
- Commit small and human, straight to `main`, no feature branches, no AI attribution, no dashes used as dashes in prose. Use pathspec commits when siblings are active.
- Keep `TODO.md` and `Fixed.md` in sync: move done items to `Fixed.md` with the commit hash and delete them from `TODO.md`. Plans live in `documentation/plans/`, finished ones in `documentation/plans/done/`.
- Safety invariants (never destroy an original, soft and confirmed delete, never touch iCloud or the phone) are in `CLAUDE.md`.
