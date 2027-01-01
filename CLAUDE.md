# CLAUDE.md — synology-native-photos

Project-specific instructions for Claude Code. These extend the global rules in `~/.claude/CLAUDE.md` (which still apply: no Claude/AI mentions in commits, no dashes in prose, commit straight to `main`, no feature branches, periodic commits).

## What we're building

A native macOS app (Apple Photos-like: browse, view, edit, delete, albums, search) that acts as a client to a Synology 925+ NAS over its Web API. Goal: help the user migrate off iCloud while keeping an independent double backup.

- **Mac-first, reusable core.** Build the best native Mac app now. Design the core logic (Synology API client, sync engine, models, local index) so a Windows UI is a future project, not a rewrite. User lives on Mac; Windows is deferred.
- **Full Apple-Photos parity is the target**, delivered in safe phases (read-only browse first, then delete/albums/search, then editing).
- **Synology-only scope.** The app touches ONLY the NAS. It never touches the iPhone camera roll, Mac Photos library, or iCloud. iCloud integration is a possible future separate project, not part of this one.

## Non-negotiable safety invariants

1. **Never destroy an original.** Edits are non-destructive: duplicate-before-edit or sidecar, upload edited copies as new assets. The original file on the NAS is immutable.
2. **Delete is soft + confirmed.** Deletes route through Synology's recycle bin / a recoverable trash, and always require confirmation. Match Apple's "Recently Deleted" safety net.
3. **Never propagate to iCloud/phone.** Nothing this app does may reach the iPhone or iCloud. They are separate, independent backups by design.

## Working rules for Claude

- **Plans live in `documentation/plans/`** using `YYYY-MM-DD-<descriptive-name>.md`. Always save the plan there (in addition to any internal plan file). When a plan is fully implemented, move it to `documentation/plans/done/` and mark `> **Status:** DONE`.
- **Delegate to sub-agents and sub-tasks aggressively to keep the main context clean.** Do NOT read large raw outputs (research transcripts, big JSON, long logs) into the main thread. Dispatch a sub-agent to digest raw material and return only the distilled conclusions. Parallelize independent work via the Task/Agent tools.
- **Periodic commits.** After each logical chunk of work, commit with small, human-sounding messages grouped by logical change. Never mention Claude/AI. Push when appropriate.
- **Adversarial review when it matters.** Before finalizing architecture decisions or shipping risky changes (anything touching delete, edit, or sync), run an adversarial review (skeptic sub-agents or `/ultrareview`) rather than trusting the first design.
- **Shared or platform specific.** A change goes into shared code (`core/`) only when it is genuinely right for both macOS and Windows. Anything else is platform specific: `#[cfg(windows)]` or `#[cfg(target_os = "macos")]` in the core, or code in that platform's app. A Windows fix must never change how the Mac app behaves.
- **Quality bar: catch bugs before deployment.** For a client app this means unit tests on the core, integration tests against a real/mocked DSM, UI tests for the grid and destructive actions, and a security pass on auth/secrets handling. Suggest additional test types proactively.

## Technical direction

- **UI:** SwiftUI app shell with an AppKit `NSCollectionView` (via `NSViewRepresentable`) for the photo grid, because `LazyVGrid` stutters at the 20k-100k library size. QuickLook for detail/preview.
- **Local index:** SQLite (via `rusqlite` in the Rust core) mirroring NAS state; scroll from the local DB so remote latency never blocks the UI. Two-tier thumbnail cache (memory + on-disk, keyed by Synology `cache_key`).
- **Shared core:** Rust, exposed to Swift through UniFFI (max Windows flexibility). Keep the core boundary clean regardless.
- **API:** Synology `SYNO.Foto.*` (personal) / `SYNO.FotoTeam.*` (shared) Web API, auth via `SYNO.API.Auth`. Unofficial/undocumented; version-guard against DSM releases and verify against the user's own NAS.
- **Connectivity:** LAN + Tailscale first (direct IP works for both). QuickConnect/DDNS is on the TODO for later.
- **Secrets:** DSM session/token in the macOS Keychain, never in UserDefaults.

## Repo layout

- `core/`: shared Rust core (Cargo workspace manifest at the repo root), exposed through UniFFI.
- `platforms/macos/`: the macOS app. Edit `project.yml`, then `xcodegen generate` (outside the sandbox) and commit both. Generated Swift bindings live in `platforms/macos/Generated/` and are tracked.
- `platforms/windows/`: the Windows app (WinUI 3, C#). See `documentation/platforms/windows.md`. The C# bindings in `src/MySynologyPhotos.Interop/Generated/` are tracked.
- `platforms/linux/`: the Linux app (Avalonia, C#), which shares `MySynologyPhotos.Core` and `.Interop` with Windows: a change there must build and pass on both. See `documentation/platforms/linux.md`.
- `build/`: every build output (xcframework, GitVersion.swift, dmg), gitignored.
- `scripts/shared`, `scripts/macos`, `scripts/windows`, `scripts/linux`; `scripts/test.sh core|macos|windows|linux|all`; `scripts/ci/ci.sh` is the local CI gate.
- `documentation/architecture.md` has the one page overview; `documentation/developer/` describes files, classes, build and release with diagrams. Update it with the code.

## Deferred / TODO (not in current scope)

- QuickConnect / DDNS remote-access support.
- Any iCloud / Mac Photos library integration.

## Debugging against the real NAS (OTP handling)

The user's DSM account has 2FA on, so every raw login needs a fresh OTP that expires in ~30 seconds. Asking for a new OTP on every probe is slow and annoying. Do this instead:

- **Capture the device token once, then reuse it.** DSM supports "trust this device": login with `enable_device_token=yes` returns a device token (surfaced as `Session.device_did`). The Rust `login` already handles this. On the FIRST probe of a session, ask the user for ONE fresh OTP, log in, and SAVE the session (`sid`, `syno_token`, `device_token`) to a session-scoped temp file: `$CLAUDE_JOB_DIR/tmp/syno_session.txt`.
- **Reuse for the rest of the session.** Subsequent probes reuse the saved `sid`; if it expired, re-login with the saved `device_token` (NOT an OTP), which DSM accepts without 2FA. Verified working: device-token re-login succeeds with no OTP.
- **Connection facts (verified):** host `nas.example.ts.net` (a placeholder, the repo is public: ask Sahil for the real Tailscale name and never write it into a tracked file), port `5001`, `allow_untrusted_tls: true` for quick probes (or pin the leaf cert). Photos are in **Personal space** (`SYNO.Foto.*`); Shared/`FotoTeam` returns error 801 (not enabled).
- **When to probe vs when to fix in code:** prefer reproducing a bug through the app's REAL path (`PhotosCore.login -> probe_capabilities -> crawl_space -> fetch_assets -> thumbnail`) in a throwaway `core/photoscore/examples/*.rs`, so the error seen matches the app. Delete the throwaway after; never commit it.
- **Secrets hygiene:** the session temp file is session-only (auto-cleaned with the job), never committed, never in the repo. Credentials the user pastes are for that probe only. Remind the user to rotate the DSM password if it appeared in chat. The device token is revocable in DSM.
- **Known API gotchas confirmed against this NAS:** state-reading calls (browse/thumbnail/download) require the `X-SYNO-TOKEN` header (SynoToken), not just `_sid`, or DSM returns error 119. Thumbnails/downloads key on `unit_id` (from `additional.thumbnail.unit_id`), NOT the item `id`; wrong id returns an HTML error page. `SYNO.Foto.Thumbnail` max version is 2. Browse list needs `additional=["thumbnail","resolution"]` to get `cache_key`/`unit_id`.
