# Build, test and release

Every step is a script in `scripts/`. Each script says at its top what it does
and which options it has. When a script fails, repair the script: the next
person runs the same one.

Contents: [tools](#tools), [build](#build), [how the build works](#how-the-build-works),
[tests](#tests), [versions](#versions), [signing](#signing), [make a release](#make-a-release),
[upgrade libraries and tools](#upgrade-libraries-and-tools), [when something fails](#when-something-fails).

## Tools

You need one computer for each app: a Mac for the Mac app, and Windows for the
Windows app. The Linux app builds in a container on any of them.

| For | Run once | It installs or checks |
|---|---|---|
| macOS | `scripts/macos/setup.sh`, and `brew install xcodegen` | Rust; checks Xcode 26 and Swift 6.3 |
| Windows | `pwsh scripts/windows/setup.ps1` | Rust, the C++ tools of Visual Studio, .NET. See the top of the script |
| Linux | nothing but Docker | the container has the rest, see `scripts/linux/Dockerfile` |

With `--verify` (Mac) or `-Verify` (Windows) the setup only looks and changes
nothing.

Rust has one version for everybody, in `rust-toolchain.toml`. `rustup` reads it
and downloads that version by itself.

## Build

| App | Command | Result |
|---|---|---|
| macOS | open `platforms/macos/MySynologyPhotos.xcodeproj` and build | in Xcode |
| macOS, to give away | `make dmg` | `build/macos/dist/MySynologyPhotos-<version>.dmg` |
| Windows, to try | `pwsh scripts/windows/build-app.ps1 -Configuration Debug` | `build/windows/dotnet/bin/MySynologyPhotos.App/debug_win-x64` |
| Windows, to give away | `pwsh scripts/windows/installer.ps1` | `build/windows/MySynologyPhotos-Setup-<version>.exe` |
| Linux, to try | `scripts/linux/build.sh debug`, on a Linux PC | `build/linux/dotnet/bin/MySynologyPhotos.Linux/debug_linux-x64` |
| Linux, to give away | `scripts/linux/docker.sh scripts/linux/package.sh` | `build/linux/out/mysynologyphotos_<version>_amd64.deb` and `mysynologyphotos-<version>-1.x86_64.rpm` |

On Windows run the `.sh` scripts in Git Bash. The first build takes long,
because it downloads and compiles all libraries. Later ones build only what
changed.

A Debug build of the Windows or Linux app started with the argument `demo` shows
a made up library and needs no NAS. Any password signs in, the code is 123456.

## How the build works

```mermaid
flowchart LR
    rust["core/*.rs"]
    rust -->|cargo, static library| a["libphotoscore.a"]
    rust -->|cargo| dll["photoscore.dll"]
    rust -->|cargo| so["libphotoscore.so"]

    a -->|uniffi-bindgen| swift["Generated/*.swift<br/>in git"]
    dll -->|uniffi-bindgen-cs| cs["Generated/PhotosCore.g.cs<br/>in git"]

    a --> xcf["PhotosCore.xcframework"]
    swift --> xcf
    xcf -->|xcodebuild| macapp["Mac app"] -->|dmg.sh| dmg[".dmg"]

    cs --> winapp["Windows app"]
    dll --> winapp
    winapp -->|sign, Inno Setup| exe["Setup .exe"]

    cs --> linapp["Linux app"]
    so --> linapp
    linapp -->|dpkg-deb| deb[".deb"]
    linapp -->|rpmbuild| rpm[".rpm"]
```

Three things explain most of it:

1. **The core is built first, as a library for the system.** `Cargo.toml` in the
   root lists its five crates and the versions of their libraries. `Cargo.lock`
   has the exact versions.
2. **The bindings are made from the built library**, not from the source. They
   are in git, so you see in a diff what changed for the apps, and an app can be
   read without building the core. After a change to an exported function, make
   both sets again. How: [core.md](core.md#adding-or-changing-a-method).
3. **The app is built with the usual tool of its system**: Xcode, or `dotnet`.

### macOS

`Makefile` in the root has the steps `bindings`, `xcframework` and `dmg`. Xcode
runs `make xcframework` by itself when a file of the core is newer than the
library. The Xcode project is generated: change `platforms/macos/project.yml`,
run `xcodegen generate` in that folder, and commit both. Details:
[macos-app.md](macos-app.md#5-build).

### Windows

```mermaid
flowchart TD
    installer["installer.ps1"] --> app["build-app.ps1"]
    app --> corebuild["build-core.ps1<br/>DLL and C# bindings"]
    app --> licenses["licenses.ps1<br/>license texts, Release only"]
    installer --> sign["sign.ps1"] --> cert["cert.ps1<br/>finds or makes the certificate"]
    installer --> iss["platforms/windows/installer/setup.iss<br/>Inno Setup"]
```

The Release app contains .NET and the Windows App SDK, so the user has to
install nothing else.

### Linux

```mermaid
flowchart TD
    docker["docker.sh, on the host"] --> container["container, Ubuntu 22.04"]
    container --> package["package.sh"]
    package --> build["build.sh release<br/>library and app"]
    package --> licenses["licenses.sh<br/>license texts"]
    package --> deb["build/linux/out<br/>.deb and .rpm"]
    test["test-package.sh, on the host"] --> clean["installs it on clean<br/>Ubuntu, Debian and Fedora containers"]
    deb --> test
```

- The container works on a copy of the repo in a Docker volume. It cannot change
  your files. Results come out in `build/linux/out`.
- It is Ubuntu 22.04 on purpose. A program built against its older C library
  also runs on newer systems, but not the other way round.
- The image has the Rust version of `rust-toolchain.toml`. After a change there the
  next run of `docker.sh` builds that part of the image again.
- `build.sh` makes no bindings. Make them on Windows first.
- The texts of the package (name, menu entry, what it depends on) are in
  `platforms/linux/package`.

### .NET settings

`platforms/windows/Directory.Build.props` holds for all C# projects, also for
the Linux ones, which import it. A warning is an error there. All results go to
`build/`, so there are no `bin` and `obj` folders next to the source.

## Tests

| I changed | Run |
|---|---|
| `core/` | `scripts/ci/ci.sh core` (Mac, Linux) or `pwsh scripts/ci/ci.ps1 core` (Windows), and then the apps |
| the Mac app | `scripts/ci/ci.sh macos` |
| the Windows app | `pwsh scripts/ci/ci.ps1 windows`. Without Windows, `scripts/windows/check-app.sh` finds compile errors only, see [Windows](../platforms/windows.md#test) |
| the shared C# code | the Windows line and the Linux line |
| the Linux app | `scripts/linux/docker.sh scripts/linux/test.sh` |
| the Linux package | `scripts/linux/test-package.sh` |
| the Windows installer | `pwsh scripts/windows/test-installer.ps1` |

`ci.sh` and `ci.ps1` without a word after them run everything for that computer.
**Their exit code is the gate.** They go on after a failure and print a table at
the end. A test that was skipped counts as failed on the Mac and on Linux,
because it proves nothing.

What the tests are:

| Kind | What it proves | Needs a NAS |
|---|---|---|
| core tests | every call to the NAS against a pretend server, the index, the sync, the safety rules | no |
| app logic | sign in, delete, lists, filters, with a pretend core | no |
| screens (Linux), UI test (Windows) | the real screens with the made up library | no |
| real window, installer, package | the finished program starts, updates and can be removed | no |
| `scripts/test.sh core --include-integration` | the core against a real NAS. Needs the variables `SYNO_...`, see [core.md](core.md#9-tests-and-debugging) | yes |

The Windows and Linux tests run in Debug and in Release. A mistake at the border
to the core can hide in one of them.

GitHub runs nothing by itself. `.github/workflows` has one workflow, started by
hand, that calls the same two scripts.

## Versions

| App | Where |
|---|---|
| macOS | `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `platforms/macos/project.yml`, each twice |
| Windows | `<Version>` in `MySynologyPhotos.App.csproj` |
| Linux | `<Version>` in `MySynologyPhotos.Linux.csproj` |
| core | `version` under `[workspace.package]` in `Cargo.toml`. A Mac test expects it |

The apps have their own versions and need not be equal. The name of each
installer takes its version from there.

## Signing

| App | Signed with | What the user sees |
|---|---|---|
| macOS | an "Apple Development" identity, not notarized | macOS blocks the first start on another Mac: System Settings, Privacy & Security, Open Anyway. [More](../platforms/macos.md#install) |
| Windows | a self signed certificate that `cert.ps1` makes on the PC that builds | "Windows protected your PC", then More info and Run anyway |
| Linux | nothing. A `.sha256` file lies next to the package | nothing |

The Windows key stays in the certificate store of the user who builds. It cannot
be exported and is in no file, so another PC makes a new one. To use a bought
certificate, put its thumbprint into the variable `MSP_SIGN_THUMBPRINT`. What
that costs: [the plan about it](../plans/2026-12-31-proper-signing-certificate.md).

Never commit a key, a password or a session.

## Make a release

1. Raise the version, see above. On the Mac raise `CURRENT_PROJECT_VERSION` too,
   then run `xcodegen generate` and commit both files. `TODO.md` shows whether something serious is open.
2. `scripts/shared/audit-deps.sh`: known security problems in the libraries.
3. Run the whole gate: `ci.sh` on the Mac, `ci.ps1` on Windows, `test.sh` for Linux.
4. Commit, and tag the commit, for example `git tag -a v1.1.0`. For a Mac release
   the tag must equal `MARKETING_VERSION`: nothing checks it. The installer takes
   its name from the app, and adds the commit hash when the commit has no tag.
5. Build the installers, see [Build](#build).
6. Test them: `test-installer.ps1` on Windows (it stops when the app is already
   in use on that PC), `test-package.sh` for Linux, and by hand on a Mac.
7. Try the result once against a real NAS: sign in, scroll, open a photo and a
   video, delete one photo and undo it.
8. `git push --follow-tags`, and hand out the files from `build/`. That folder is
   not in git, so keep the files somewhere.

## Upgrade libraries and tools

| What | Where | Take care |
|---|---|---|
| Rust | `rust-toolchain.toml` | a new version may find new warnings, which stop the gate |
| Rust libraries | `Cargo.toml`, then `cargo update` | |
| UniFFI | `Cargo.toml` of `photoscore` and `models` | together with `$BindgenTag` and `$BindgenCommit` in `build-core.ps1`, then make both sets of bindings |
| C# libraries | the `.csproj` files | the Avalonia packages all need the same version |
| .NET | `TargetFramework` in the `.csproj` files, and `scripts/linux/Dockerfile` | |

A new library needs a license text. Every Mac build (`scripts/macos/licenses.sh`)
and the Windows and Linux release builds stop when they find none, and say which
one it is.

## When something fails

| What you see | What to do |
|---|---|
| `cargo` not found | run the setup script, then open a new terminal |
| `uniffi contract` or checksum error at the start of an app | the bindings and the library are from different source. Build the core again and make the bindings |
| `ci.ps1` fails at `bindings` | the core changed and the C# file did not. Run `build-core.ps1` and commit the result |
| a class does not implement an interface, after a change of the core | add the new function to the pretend cores, see [core.md](core.md#adding-or-changing-a-method) |
| Xcode does not know a new Swift file | `xcodegen generate` |
| a file cannot be written during a Windows build | the app is still running. Close it |
| Windows screenshots are blank | the screen was off. The app is fine |
| the Linux build is strange after many changes | take a fresh copy: `scripts/linux/docker.sh -t fresh ...` |
| `docker` cannot connect | start Docker Desktop |
| not enough disk space | delete `build/` and `target/`. `docker volume ls` shows the volumes `mysynologyphotos-linux-...`, which can go too |
