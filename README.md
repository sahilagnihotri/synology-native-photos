# synology-native-photos

A native photo app for a Synology NAS, in the spirit of Apple Photos: browse,
view, edit non-destructively, delete safely to the recycle bin, albums and
search. It talks only to the NAS over the DSM Web API.

- `core/`: shared Rust core (API client, sync, local index), exposed through UniFFI.
- `platforms/macos/`: the macOS app (SwiftUI and AppKit).
- `platforms/windows/`: the Windows app (WinUI 3), see `documentation/platforms/windows.md`.
- `platforms/linux/`: the Linux app (Avalonia), see `documentation/platforms/linux.md`.

To work on the code, start with the developer guide in
[`documentation/developer/`](documentation/developer/README.md): diagrams, what
each file and class does, and how to build, test and release.
See `documentation/architecture.md` for how the pieces fit, and
`documentation/platforms/` for per platform build and test notes.

## Quick start (macOS)

```bash
scripts/macos/setup.sh        # toolchain, idempotent
scripts/test.sh               # core and macOS unit tests
scripts/ci/ci.sh              # the full local CI gate
```

Author: Sahil Agnihotri. Copyright (c) 2026 Sahil Agnihotri, under the MIT License in `LICENSE`.
