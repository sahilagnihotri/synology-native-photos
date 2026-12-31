# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2026-12-31): open items that this Windows PC can close

Pathspec commits only, never `git add -A`. Workers commit, the orchestrator pushes.

| ID | Goal | Owned paths | Status | TODO |
|----|------|-------------|--------|------|
| B1 | Browse and sign in while a sync runs | `core/` | verified (`d939b6c`): core tests, clippy, falsified | R2-7, AV-4, R2-9 |
| B2 | API versions after sign in, old comments | `core/`, comments in `platforms/macos/` | verified (`d939b6c`) | CORE-1, CORE-2, MAC-2 |
| B3 | Core calls and shared logic for favorites and albums | `core/`, `platforms/windows/src/MySynologyPhotos.Core`, `.Interop`, `App/Demo`, `App/Services.cs`, `platforms/macos/Generated` | verified (`6c123bf`): core tests, 170 shared tests, falsified | NAS-W2, albums |
| B4.1 | Windows screens for favorites and albums | `platforms/windows/src/MySynologyPhotos.App` (not `Demo`, not `Services.cs`), `scripts/windows/test-ui.ps1` | in-progress | NAS-W2, albums |
| B4.2 | Linux screens for favorites and albums | `platforms/linux/src/MySynologyPhotos.Linux` (not `Grid/PhotoGrid.cs`), new `ScreenTests/AlbumTests.cs` | in-progress | NAS-W2, albums |
| B5 | rpm, man page, sharper icon | `platforms/linux/package`, `scripts/linux/package*.sh`, `test-package.sh`, `Dockerfile`, `licenses.sh`, `documentation/platforms/linux.md` | in-progress | LNX-2, LNX-7 |
| B6 | Tests: viewer closing while a page loads, drag out | `platforms/linux/tests/.../ScreenTests` (not `AlbumTests.cs`), new files in `MySynologyPhotos.Tests`, `scripts/linux/test-ui.sh`, `Grid/PhotoGrid.cs` of Linux | in-progress | WIN-12, LNX-5 |
| B7 | Review, full checks, installers, documentation | everything, after the others | queued | |

Blocked on the user: DSM password change, `photosclient` user.
