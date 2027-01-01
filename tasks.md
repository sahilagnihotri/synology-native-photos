# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-01): small open items

| ID | Goal | Owned paths | Status | TODO |
|----|------|-------------|--------|------|
| S1 | Core: download cut off over http, tests that assert what is sent, tests that could not fail, error for a refused sync | `core/` | in-progress | CORE-3, R1-12, R3-9, REV-F5 |
| S2 | Windows and shared C#: progress before a delete and the album dialog, album count after a removal, selection while a list grows, menus in the UI test | `platforms/windows/`, `scripts/windows/` | in-progress | ALB-6, ALB-3, TEST-1 (Windows) |
| S3 | Linux: keyboard after opening an album, window test for albums and favorites, HEIC colours from nclx, Fedora without RPM Fusion, pinned Rust in the image | `platforms/linux/`, `scripts/linux/` | in-progress | ALB-5, TEST-1 (Linux), LNX-7, LNX-8, LNX-9 |
| S4 | NAS address, old hashes and bundle ids, warnings in a Mac test, TLDR, docs | root files, `documentation/`, `platforms/macos/` | in-progress | REPO-1, R6-3, REV-F6 |

Blocked on the user: DSM password change, `photosclient` user, the checks on the Mac (WIN-4).
