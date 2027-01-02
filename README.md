# MySynology Photos

A photo app for a Synology NAS, in the spirit of Apple Photos, for macOS,
Windows and Linux. It talks to your NAS and keeps your photos there. An original
is never changed, a delete goes to the recycle bin of the NAS, and nothing
reaches your phone or iCloud.

## What it can do

| | Mac | Windows | Linux |
|---|---|---|---|
| Library by day, personal and shared space | yes | yes | yes |
| Search, and filter by type, date, rating, person or place | yes | yes | yes |
| People, places, subjects, tags | yes | yes | yes |
| Make and delete albums, add and remove photos, favorites | yes | yes | yes |
| Photos on a map | Apple Maps, with streets | own map, no streets | own map, no streets |
| View photos, play videos, show the details | yes | yes | yes |
| Crop and rotate, saved as a new photo | yes, also flip and fixed shapes | yes | yes |
| Delete with undo, Recently Deleted | yes | yes | yes |
| Save a copy, drag photos out of the app | yes | yes | yes |
| Open a photo in another app | no | yes | yes |
| Light and dark theme | yes | yes | yes |

Albums and favorites can be changed in the personal space only, and not in
shared or smart albums. Undo is for the personal space too.

Not there yet: uploading photos, naming people, changing tags, share links,
QuickConnect.

## Install

There is no download yet: build the installer first, see
[Build and release](documentation/developer/build-and-release.md#build). Then:

| System | Needs | How |
|---|---|---|
| [Mac](documentation/platforms/macos.md#install) | macOS 26, Apple silicon | open the `.dmg` and drag the app to Applications. macOS blocks the first start: allow it in System Settings, Privacy & Security, Open Anyway |
| [Windows](documentation/platforms/windows.md#install) | Windows 10 (2004) or later, 64 bit | run the Setup program. At "Windows protected your PC" choose More info, then Run anyway |
| [Linux](documentation/platforms/linux.md#install) | Ubuntu 22.04, Debian 12, Fedora 44 or later, 64 bit Intel or AMD | install the `.deb` or the `.rpm` |

You sign in with the https address of your NAS, for example
`https://nas.example.ts.net:5001`, and your DSM account. Two factor codes work.

## When you sign out

The session, the local index and the downloaded photos are removed from the
computer. The photos on the NAS stay. If you chose to stay signed in, the
computer stays a trusted device: the next sign in needs the password but no code.

## Known limits

- The Mac app is not notarized by Apple, which is why macOS
  blocks its first start. The Windows installer has a self signed certificate, and the
  Linux packages are not signed.
- Delete is refused while the recycle bin of the NAS is off. An account that is
  not an administrator cannot see that setting, so the app warns first.
- The Synology Photos API is not documented. An update of DSM can break things.

## Work on the code

| System | Set up | Check everything |
|---|---|---|
| macOS | `scripts/macos/setup.sh` | `scripts/ci/ci.sh all` |
| Windows | `pwsh scripts/windows/setup.ps1` | `pwsh scripts/ci/ci.ps1 all` |
| Linux, or any system with Docker | nothing | `scripts/linux/docker.sh scripts/linux/test.sh` |

- [TLDR](TLDR.md): the short version, with the state of each app
- [Developer guide](documentation/developer/README.md): diagrams, files, how to
  build, test and release
- [Architecture](documentation/architecture.md): how the pieces fit, on one page
- [Scripts](scripts/README.md)

Author: Sahil Agnihotri. Copyright (c) 2026 Sahil Agnihotri, under the MIT
License in [LICENSE](LICENSE).
