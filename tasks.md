# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-02): the Mac app gets on par with Windows

| ID | Goal | Owned paths (under `platforms/macos/`) | Owner | Status | Closes |
|---|---|---|---|---|---|
| MAC.3.5 | Albums, favorites, Save a copy. Committed (`13bf023`, `9f29954`, `d86b1a0`, `0d26dff`), review runs | `MySynologyPhotos/Albums/`, `Actions/`, `Sidebar/`, `Menu/` | mac-albums | awaiting-verification | ALB-1 |
| MAC.3.9 | Ask before the editor is left, drag out of an edited or large original | `Detail/`, `Thumbnails/`, `Grid/PhotoDragExport.swift` | mac-editor | in-progress | none |
| MAC.3.10 | Recently Deleted, tiles, map, sync errors | `Trash/`, `Discovery/`, `Map/`, `Session/CrawlProgressModel.swift` | mac-albums | in-progress | none |
| MAC.4 | Full gate, review of `06f9be4`, app build, docs | `documentation/`, `TODO.md`, `Fixed.md`, `tasks.md` | main | in-progress | WIN-4 |

`RootView.swift` is shared: check that it is clean, edit, build and commit in one go.

Blocked on the user: DSM password change, `photosclient` user.
