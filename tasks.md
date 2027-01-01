# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-02): the Mac app gets on par with Windows

| ID | Goal | Owned paths (under `platforms/macos/`) | Owner | Status | Closes |
|---|---|---|---|---|---|
| MAC.3.1, MAC.3.2 | Delete acts on what the user saw or on nothing, undo only on a certain match | `MySynologyPhotos/Grid/` | main | awaiting-verification (`e8ed3a3`, review runs) | R5-3, R5-8, R5-10, R5-11 |
| MAC.3.3 | Session expiry, changed certificate, sign in checks | `MySynologyPhotos/Auth/`, `CoreBridge/`, `MySynologyPhotosApp.swift` | main | in-progress | R4-8, MAC-1 |
| MAC.3.4 | Sync keeps the selection and the photo in the viewer, a failed count is not "No photos" | `Grid/WindowedDataSource.swift`, `Detail/DetailPagingModel.swift` | main | queued | R5-13, R5-14 |
| MAC.3.5 | Albums, favorites, Save a copy | new `MySynologyPhotos/Albums/` and `Actions/`, `Sidebar/`, `Menu/`, `FakePhotosCore.swift` | mac-albums | in-progress | ALB-1 |
| MAC.3.6 | The edited copy keeps colour profile and metadata | `Detail/CropRotateTransform.swift`, `Detail/PhotoEditor*.swift` | mac-editor | in-progress | R4-9 |

`RootView.swift` is shared: check that it is clean, edit, build and commit in one go.

Blocked on the user: DSM password change, `photosclient` user.
