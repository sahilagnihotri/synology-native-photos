# Linux app

An Avalonia app in C# with the features of the Windows app, which it shares its
logic with (`platforms/windows/src/MySynologyPhotos.Core`). The screens and
everything that touches the system are its own. Design and decisions:
`documentation/plans/done/2026-12-31-linux-app.md`.

Like the Windows app it draws its own map without streets, and shows a
certificate it does not know with its fingerprint. The keys and the
rules for saved copies are the same too, see [windows.md](windows.md#keys).
Ctrl+F goes to the search box.

## Install

On Ubuntu 22.04 or later, Debian 12 or later, and systems based on them, 64 bit
Intel or AMD:

    sudo apt install ./mysynologyphotos_<version>_amd64.deb

On Fedora 44 or later, 64 bit Intel or AMD:

    sudo dnf install ./mysynologyphotos-<version>-1.x86_64.rpm

It is then in the menu as MySynology Photos. Install a newer file the same way
to update. The packages are not signed; `sha256sum -c` with the `.sha256` file
next to each shows whether a copy is complete. The command is `mysynologyphotos`;
`man mysynologyphotos` describes it.

### HEIC photos and HEVC videos on Fedora

Fedora leaves the HEVC decoder out because of patents. Without it the app shows
the preview from the NAS for the HEIC photos of an iPhone instead of the
original and cannot edit them, and shows a message for videos recorded in HEVC. JPEG, AVIF, and videos in
H.264, AV1 and VP9 work. The decoder is in RPM Fusion, a repository of others:

    sudo dnf install https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm
    sudo dnf install libheif-freeworld libavcodec-freeworld

On a system that has RPM Fusion already, the second command is enough. The app
asks for both when it is installed, but `dnf` does not always bring them.

### What it keeps on the PC

- Sign in, device trust and the approved certificate: the keyring of the desktop
  (GNOME Keyring, KWallet or another with the Secret Service). Without one the
  app works, and asks for the sign in at every start. Nothing secret is ever
  written to a file.
- Index, thumbnails and opened originals: `~/.local/share/MySynologyPhotos`,
  readable for the user only.

Signing out removes the session, the index, the thumbnails and the originals. The
approved certificate and the device trust stay: the password alone is then enough
to sign in on this PC. Signing in once without "Keep me signed in on this PC"
removes the device trust.

Removing the package leaves both, because they belong to the user. To remove
them too, run this before `sudo apt remove mysynologyphotos`, or on Fedora
`sudo dnf remove mysynologyphotos`:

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
| `scripts/linux/docker.sh scripts/linux/package.sh` | the packages for Debian, Ubuntu and Fedora, in `build/linux/out` |
| `scripts/linux/docker.sh scripts/linux/build.sh release` | the app alone |

On a Linux PC with the tools of `scripts/linux/Dockerfile` the scripts also run
without `docker.sh`. The container is Ubuntu 22.04, because a program built
there also runs on newer systems.

The version is `<Version>` in `MySynologyPhotos.Linux.csproj`.

Both packages hold the same files. What differs is in `platforms/linux/package`:
`control.in`, `depends` and `recommends` for Debian and Ubuntu,
`mysynologyphotos.spec.in`, `rpm-requires` and `rpm-recommends` for Fedora.
The man page is `mysynologyphotos.1.in`. Change it when the command line changes.
The icons are drawn from `mysynologyphotos.svg`, which has the same numbers as
the drawing in `scripts/windows/build-icon.ps1`.

## Test

| Command | What it covers |
|---|---|
| `scripts/linux/docker.sh scripts/linux/test.sh` | all of the following |
| `... test.sh shared` | the logic shared with Windows, in Debug and Release |
| `... test.sh pieces` | keyring, pictures and HEIC, the editor, one app at a time, in Debug and Release |
| `... test.sh screens` | every screen on the made up library, with mouse and keys, without a display |
| `... test.sh window` | the real program in a window: focus, menus, albums and favorites, the save window, a second start |
| `scripts/linux/test-package.sh` | installs, starts, updates and removes the packages on Ubuntu 22.04 and 24.04, Debian 12 and 13, Fedora 44 and 45. On Fedora also HEIC and HEVC, without and with RPM Fusion, for which it builds the screen tests. `--no-window` leaves that out |

`SCREENS=<folder>` makes the screen tests save pictures. A Debug build started
with the argument `demo` shows the made up library: any password signs in, the
code is 123456.
