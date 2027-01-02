# TLDR

MySynology Photos shows, edits and deletes the photos on a Synology NAS, in the
style of Apple Photos. What each app can do is in the
[table of the README](README.md#what-it-can-do).

## Where it stands (2027-01-02)

| App | State | How to make the installer |
|---|---|---|
| macOS 26, Apple silicon | 1.1.0, in preparation. Same features as Windows. Tested with unit tests, not yet by hand against a NAS (MAC-4) | `make dmg` |
| Windows 10 and 11 | 1.0.0. Changed since the last build, so build and test it again (MAC-22) | `pwsh scripts/windows/installer.ps1` |
| Ubuntu, Debian, Fedora | 1.0.0, tested | `scripts/linux/docker.sh scripts/linux/package.sh` |

No installer is published.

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

- [Developer guide](documentation/developer/README.md): how it works, with diagrams
- Install and use: [Mac](documentation/platforms/macos.md),
  [Windows](documentation/platforms/windows.md), [Linux](documentation/platforms/linux.md)
- [TODO.md](TODO.md): what is open. [Fixed.md](Fixed.md): what is done, with commits
