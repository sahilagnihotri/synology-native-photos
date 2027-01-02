# Windows app

WinUI 3 in C# over the shared Rust core. How to install, build, test and sign
it: [windows.md](../../documentation/platforms/windows.md). The Linux app uses
`Interop` and `Core` too, so a change there must pass on both systems.

- `src/MySynologyPhotos.Interop`: the generated C# bindings of the core
- `src/MySynologyPhotos.Core`: the logic without any UI, covered by the tests
- `src/MySynologyPhotos.App`: the app
- `tests/MySynologyPhotos.Tests`: the tests of the logic
- `installer/setup.iss`: the setup program
