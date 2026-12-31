# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2026-12-31): Linux app

The Windows app is finished (`Fixed.md`); its open items are WIN-4 to WIN-14 in
`TODO.md`.

| ID | Goal | Paths | Status |
|----|------|-------|--------|
| LNX-1.3 | keyring, HEIC, image editor, single instance, with tests | `platforms/linux/src/MySynologyPhotos.Linux/Platform/`, `platforms/linux/tests/` | in-progress |
| LNX-1.4 | screens in Avalonia | the rest of `platforms/linux/src/MySynologyPhotos.Linux/` | in-progress |
| LNX-1.6 | `.deb`, license texts, install test | `platforms/linux/package/`, `scripts/linux/package.sh`, `scripts/linux/licenses.sh`, `scripts/linux/test-package.sh` | in-progress |
| LNX-1.5 | test of the real window | `scripts/linux/test-ui.sh` | queued |

Blocked on the user: DSM password change, `photosclient` user.
