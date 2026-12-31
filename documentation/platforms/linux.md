# Linux app

An Avalonia app in C# with the features of the Windows app, which it shares its
logic with (`platforms/windows/src/MySynologyPhotos.Core`). The screens and
everything that touches the system are its own. Design and decisions:
`documentation/plans/done/2026-12-31-linux-app.md`.

Like the Windows app it draws its own map without streets, and shows a
certificate it does not know with its fingerprint. The keys are the same too,
see `windows.md`, and Ctrl+F goes to the search box.

## Install

On Ubuntu 22.04 or later, Debian 12 or later, and systems based on them, 64 bit
Intel or AMD:

    sudo apt install ./mysynologyphotos_<version>_amd64.deb

It is then in the menu as MySynology Photos. Install a newer file the same way
to update. The package is not signed; `sha256sum -c` with the `.sha256` file
next to it shows whether a copy is complete. The command is `mysynologyphotos`.

### What it keeps on the PC

- Sign in, device trust and the approved certificate: the keyring of the desktop
  (GNOME Keyring, KWallet or another with the Secret Service). Without one the
  app works, and asks for the sign in at every start. Nothing secret is ever
  written to a file.
- Index, thumbnails and opened originals: `~/.local/share/MySynologyPhotos`,
  readable for the user only.

Removing the package leaves both, because they belong to the user. To remove
them too, run this before `sudo apt remove mysynologyphotos`:

    mysynologyphotos forget

The photos on the NAS are not touched.

### Under WSL

The package installs and the app opens under WSL 2 with WSLg (tried with Ubuntu
24.04, up to the sign in page). `apt` installs GNOME Keyring with it. Nothing
unlocks that keyring when WSL starts, so expect its password question. Without a
keyring the app asks for the sign in at every start.

## Build

Everything runs in a container, also from Windows (in Git Bash) and macOS. Only
Docker is needed:

| Command | What it does |
|---|---|
| `scripts/linux/docker.sh scripts/linux/package.sh` | the package, in `build/linux/out` |
| `scripts/linux/docker.sh scripts/linux/build.sh release` | the app alone |

On a Linux PC with the tools of `scripts/linux/Dockerfile` the scripts also run
without `docker.sh`. The container is Ubuntu 22.04, because a program built
there also runs on newer systems.

The version is `<Version>` in `MySynologyPhotos.Linux.csproj`.

## Test

| Command | What it covers |
|---|---|
| `scripts/linux/docker.sh scripts/linux/test.sh` | all of the following |
| `... test.sh shared` | the logic shared with Windows, in Debug and Release |
| `... test.sh pieces` | keyring, pictures and HEIC, the editor, one app at a time, in Debug and Release |
| `... test.sh screens` | every screen on the made up library, with mouse and keys, without a display |
| `... test.sh window` | the real program in a window: focus, menus, the save window, a second start |
| `scripts/linux/test-package.sh` | installs, starts, updates and removes the package on Ubuntu 22.04 and 24.04, Debian 12 and 13 |

`SCREENS=<folder>` makes the screen tests save pictures. A Debug build started
with the argument `demo` shows the made up library: any password signs in, the
code is 123456.
