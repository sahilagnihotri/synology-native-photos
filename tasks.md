# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-02, 16:55): one worker left, `mac-grid`

At most two agents until 20:40 (usage limit). New ones start on Sonnet; Opus only for
reviews of deletes, accounts and security.

`RootView.swift` belongs to `mac-session`; others ask it for a hookup. No new Swift files
without asking the main session, because the Xcode project would change under everybody.
Workers commit only their own paths and do not touch `TODO.md`, `Fixed.md` or this file.

**Goes on since 15:41 on 2027-01-02.** All clear planned for about 18:30. Uncommitted Mac files in the
tree belong to the workers below, leave them. REL-1 is in the `Makefile` (`356bd3a`).
A trial Release build of `64c5186` is 1.1.0 (2)
without `get-task-allow`.

| Worker | Items | Owned paths | Status |
| --- | --- | --- | --- |
| core | R4-10, REV-F5, R1-12, R3-8, plan for AV-5 | `core/`, `platforms/macos/Generated`, `platforms/windows/src/MySynologyPhotos.Interop/Generated` | done, 544 passed in debug and release on the current core |
| mac-session | MAC-19 (`1b4b53b`) and FR-2 (`a88ee1c`) verified, nothing open before the release | `RootView.swift`, `MySynologyPhotosApp.swift`, `Auth/`, `Session/`, `Map/`, `Menu/`, `Sidebar/`, `CoreBridge/` and their tests | done |
| mac-grid | MAC-16, selection badge, scrubber jump, Home and End, tile size, video length, count | `Grid/`, `Filter/`, `Search/` and their tests | in-progress: FR-1, last line of FR-6, a test that waits a fixed 60 ms |
| mac-viewer | done for the release, swipe paging waits (MAC-33) | `Detail/` and its tests | done |
| mac-files | MAC-20, MAC-12, MAC-11, R4-7, settings of MAC-9 | `Thumbnails/`, `Actions/`, `Settings/`, `About/`, `Discovery/` and their tests, `FakePhotosCore.swift` | done, full Mac run on `d4c6036`: 859 passed (Debug) |
| dotnet | MAC-23, MAC-24, TEST-2 | `platforms/windows` and `platforms/linux` without `Generated` | verified on `29847d4` with the current core: shared 208 and pieces 72 (Debug and Release), screens 128, window 54 checks, 0 skipped. The WinUI app is not compiled (MAC-22) |
| mac-files, second part | IndexWatch for RR-5, RR-6, required epoch of RR-2 | `CoreBridge/PhotosCoreClient.swift`, `Session/SignOutController.swift` and their tests (from mac-session) | done (`651f884`, `174a5fb`, `025e248`) |
| final-review-accounts | last review of accounts | nothing, read only | done: ACC-1 to ACC-5 |
| final-review-mac | last review of the Mac actions, then FR-3, FR-4, FR-6 | `OriginalImageCache.swift`, `GridKeyAction.swift`, `PhotoSelectionModel.swift` and their tests | done |
| windows-compile | `scripts/windows/check-app.sh` (`46319bd`), ACC-2 in C# (`0d2024d`) | nothing now | done |
| release-prep | what a Mac release needs, draft notes, list to try by hand | nothing in the repo | done, the build is left |
| docs | all guides in line with the code, second pass after the last fixes | `README.md`, `TLDR.md`, `documentation/` without plans, reviews, research and design, `platforms/windows/README.md`, `scripts/README.md` | done |
| round-review | read the risky commits of this round | nothing, read only | done, findings below |

Findings of `round-review`, each a fix before this round counts as done:

| ID | Finding | Owner | Status |
| --- | --- | --- | --- |
| RR-1 | A quit during a sign out leaves the originals and thumbnails of the old account on disk (from `7f9288e`) | core | awaiting-verification (`8f413e3`) |
| RR-2 | The editor does not pass the session, so an edit can go to another account (`8de54ca` is not connected) | mac-viewer, mac-files | verified (`ae15038`, required parameter `025e248`) |
| RR-3 | A photo that comes back stays missing from an opened map marker (`efa330d`) | dotnet | verified (`c8f1333`, `a30296a`) |
| RR-4 | A large sync can shrink a selection without a word (`a763ccd`) | mac-grid | verified (`034f339`, read by the main session) |
| RR-5 | Select All with a filter, during a sync, can take a photo that was not on screen (older than this round, touches delete) | mac-grid | verified (`76763f2`, read by the main session) |
| RR-6 | A slow sign out can wipe the caches of the person who signs in next | mac-files | verified (`174a5fb`, read by the main session) |
| RR-8 | Viewer, editor and drag use another cache key than Save a Copy | mac-viewer, mac-grid | awaiting-verification (`c94d3fb`, `e7d149d`) |
| FR-1 | A drag of a large selection leaves out photos that are not loaded, without a word (older) | mac-grid | in-progress |
| FR-2 | The open viewer takes the keyboard from the search field, Backspace then asks to delete (older) | mac-viewer, mac-session | verified (`6d5ffce`, `a88ee1c`) |
| FR-3 | Each zoom step can decode the large picture again (older) | final-review-mac | verified (`d9e3951`) |
| FR-4 | Space held down closes a photo and opens it again | final-review-mac | verified (`2bd6ab0`) |
| FR-5 | A drag takes a damaged cached file (older) | nobody | moved to MAC-29 |
| FR-6 | Shift click can start from a photo of the list before (older) | final-review-mac | one line left (`9b2f638`), mac-grid |
| TEST-3 | The Mac unit run hung now and then: a drag test showed a real alert (`c94d3fb`) | main session | verified (`c2fd140`) |
| ACC-1 | The Mac forgets the session only after the NAS answered the sign out, so a quit meanwhile signs in again (older) | mac-files | verified (`174a5fb`) |
| ACC-2 | A slow sign out throws the next person back to the sign in form. Same as RR-6 on the Mac; also in `SignInModel.cs` | mac-files, windows-compile | verified (`0d2024d` in C#, `174a5fb` on the Mac) |

Blocked on the user: MAC-4 (try by hand), MAC-22 (Windows build), DSM password change,
`photosclient` user.
