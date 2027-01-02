# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-02): the Mac app gets on par with Windows

| ID | Goal | Owned paths (under `platforms/macos/`) | Owner | Status | Closes |
|---|---|---|---|---|---|
| MAC.3.9 | Ask before the editor is left, drag out of an edited or large original | `Detail/`, `Thumbnails/`, `Grid/PhotoDragExport.swift` | mac-editor | in-progress | none |
| MAC.3.10 | Recently Deleted, tiles, map, sync errors | `Trash/`, `Discovery/`, `Map/`, `Session/CrawlProgressModel.swift` | mac-albums | in-progress | none |
| MAC.4 | Full gate, app build, docs. Both reviews are done and their defects fixed or in `TODO.md` | `documentation/`, `TODO.md`, `Fixed.md`, `tasks.md` | main | in-progress | none |

`RootView.swift` is shared: check that it is clean, edit, build and commit in one go.

Blocked on the user: DSM password change, `photosclient` user.
