# TLDR

MySynology Photos shows, edits and deletes the photos on a Synology NAS, in the
style of Apple Photos. The app talks to the NAS and to nothing else.

## Where it stands (2027-01-01)

| App | State | How to make the installer |
|---|---|---|
| Windows 10 and 11 | 1.0.0, tested | `pwsh scripts/windows/installer.ps1` |
| Ubuntu, Debian, Fedora | 1.0.0, tested | `scripts/linux/docker.sh scripts/linux/package.sh` |
| macOS | works, but not built or tested since the shared core changed (WIN-4) | `make dmg` |

Nothing is published. All apps browse, search, filter, show a map, play videos,
crop and rotate, delete with undo, and restore. Changing albums and favorites
works on Windows and Linux, not on the Mac yet (ALB-1).

## Three rules

1. An original is never changed. An edit becomes a new photo.
2. A delete asks first and goes to the recycle bin of the NAS.
3. Nothing reaches the phone or iCloud.

## Check everything

| System | Command |
|---|---|
| Windows | `pwsh scripts/ci/ci.ps1 all` |
| Linux, or any system with Docker | `scripts/linux/docker.sh scripts/linux/test.sh` |
| macOS | `scripts/ci/ci.sh all` |

## Where to read on

- `documentation/developer/README.md`: how it works, with diagrams
- `documentation/platforms/`: install and use, per system
- `TODO.md`: what is open. `Fixed.md`: what is done, with commits
