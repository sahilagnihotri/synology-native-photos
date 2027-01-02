# Developer guide: start here

These pages let you understand, build and change this project with nothing but
the repo and an editor. Read this page first, then the one for your task.

| Page | Read it when |
|---|---|
| [Build and release](build-and-release.md) | you set up a PC, build, test, or make an installer |
| [The Rust core](core.md) | you change how the app talks to the NAS, syncs, or stores its index |
| [The macOS app](macos-app.md) | you change the Mac app |
| [The Windows and Linux apps](windows-and-linux-apps.md) | you change one of these two |

The short pages for users and for quick commands are in
[documentation/platforms](../platforms). Why things were decided is in
[documentation/plans/done](../plans/done), and what is still open in
[TODO.md](../../TODO.md).

## What it is

A photo app for a Synology NAS: browse, view, edit, delete, albums and search. The NAS
holds the photos. The app keeps an index of them on the PC, so that scrolling
through many thousands of photos never waits for the network.

Three rules come before every feature:

1. **An original is never changed.** An edit is uploaded as a new photo.
2. **A delete asks first and can be undone.** Photos go to the recycle bin of
   the NAS.
3. **The app talks to the NAS only.** It never touches a phone, the photo
   library of the system, or iCloud.

## The parts

```mermaid
flowchart TD
    subgraph apps["Apps: screens and everything that touches the system"]
        mac["macOS app<br/>platforms/macos<br/>Swift, SwiftUI and AppKit"]
        win["Windows app<br/>platforms/windows, project App<br/>C#, WinUI 3"]
        lin["Linux app<br/>platforms/linux<br/>C#, Avalonia"]
    end
    shared["Shared C# logic<br/>platforms/windows, project Core<br/>sign in, sync, delete, lists, filters"]
    swift["Generated Swift bindings<br/>platforms/macos/Generated"]
    csharp["Generated C# bindings<br/>platforms/windows, project Interop"]
    core["Rust core<br/>core/<br/>NAS client, sync, index"]
    db[("SQLite index<br/>on the PC")]
    nas[("Synology NAS<br/>DSM Web API over https")]

    mac --> swift --> core
    win --> shared
    lin --> shared
    shared --> csharp --> core
    core --> db
    core --> nas
```

- **The core** does everything that is not a screen and is the same everywhere.
  The apps see one class of it, `PhotosCore`.
- **The bindings** are generated from the core by a tool named UniFFI, and are
  kept in git. Nobody edits them by hand.
- **The apps** are separate programs that look and behave like others on their
  system. The Mac app has its own logic in Swift. The Windows and Linux apps
  share theirs.

A change goes into shared code only when it is right for every system that uses
it. Anything else stays with its own system. This keeps a fix for one app from
breaking another.

## What happens when you open the app

This is the most important flow. It is the same in all three apps.

```mermaid
sequenceDiagram
    participant U as User
    participant A as App
    participant C as Core
    participant D as Index (SQLite)
    participant N as NAS

    U->>A: starts the app
    A->>A: reads the session from the secret store
    A->>C: restore_session
    C->>N: is this session still good?
    N-->>C: yes
    A->>C: fetch_assets (one page of the list)
    C->>D: read rows
    D-->>A: photos, at once
    A->>C: thumbnail (for each photo on screen)
    C->>N: only when the picture is not on the PC yet
    par in the background
        A->>C: crawl_space or reconcile_delta
        C->>N: what is new, changed or gone?
        C->>D: update rows
        A->>A: shows the list again
    end
```

Sign in, delete, edit and the others have their own diagrams on the pages of
the core and the apps.

## What is kept where

| What | Where |
|---|---|
| Photos | only the NAS |
| Session and device trust | macOS Keychain, Windows Credential Manager, or the keyring of the Linux desktop. Never in a file |
| Approved certificate | on the Mac a file, on Windows and Linux the same store as the session |
| Index, thumbnails, opened originals | the folder of the app for this user. Can be deleted: the app loads them again |
| Settings | on the Mac the defaults of the system, on Windows and Linux `settings.json` |

The exact paths are in the page of each app.

## Folders

```
core/                 the Rust core, five crates
platforms/macos/      the Mac app. Its Xcode project is generated from project.yml
platforms/windows/    the Windows app, and the C# code that Linux shares
platforms/linux/      the Linux app and what its package needs
scripts/              everything you run, by system. test.sh and ci/ are the entry points
documentation/        these pages, plans, reviews, notes about the API
build/                all results. Not in git, can be deleted
TODO.md  Fixed.md     open work, finished work
```

## Where do I start when I want to ...

| Task | Start here |
|---|---|
| fix what a screen shows or how it behaves | "Where do I change X" in the page of that app |
| fix something in both the Windows and the Linux app | `platforms/windows/src/MySynologyPhotos.Core` |
| add a call to the NAS | [core.md, adding a method](core.md#adding-or-changing-a-method) |
| add a column to the index | [core.md, adding a column](core.md#adding-a-column) |
| find out why the NAS answers strangely | [core.md, quirks of the API](core.md#8-quirks-of-the-synology-api) |
| repair the app after an update of DSM | [the API versions page](../synology-api-versions.md), then the quirks above |
| try a change without a NAS | the made up library, [windows-and-linux-apps.md](windows-and-linux-apps.md#the-made-up-library) |
| make a new installer | [build-and-release.md](build-and-release.md#make-a-release) |

A good first hour: build the app for your system, start it with the made up
library (Windows and Linux) or run its tests (Mac), then follow one click from
the screen down to the core with the diagrams next to you.

## Working on it

1. Make the change, with a test that fails without it.
2. Run the check for your system, see
   [Tests](build-and-release.md#tests). A change in `core/` or in the shared
   C# code needs the check of every app that uses it.
3. Commit to `main`. There are no other branches. The tag of a release is made
   from there.
4. Move finished items from `TODO.md` to `Fixed.md`.

## Words

| Word | Meaning |
|---|---|
| DSM | the operating system of the NAS |
| Personal, Shared | the two photo spaces of Synology Photos. In the API: `SYNO.Foto` and `SYNO.FotoTeam` |
| asset | a photo or a video |
| crawl | the first full read of the library |
| reconcile, delta | a later sync that looks for differences |
| pin | the one certificate that the user approved for this NAS |
| device token | stands in for the two-factor code on a PC that is trusted |
| FFI, bindings | the border between Rust and Swift or C#, and the generated code that crosses it |
| facade | `PhotosCore`, the one class of the core that apps see |
