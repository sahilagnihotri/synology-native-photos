#!/usr/bin/env bash
# Collects the license texts of everything the Mac app is delivered with.
# Output: <folder>/ThirdPartyNotices.txt (the libraries of the core),
# RustStandardLibrary.html and MySynologyPhotos.txt.
# The app target runs it before signing, so every build has the texts. It stops
# when a library has no text, so a new dependency cannot get in without one. The
# app has no Swift packages and no fonts of its own.
# Usage: scripts/macos/licenses.sh [<folder>]     default: build/macos/licenses
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
load_cargo_env
OUT="${1:-build/macos/licenses}"
TARGET=aarch64-apple-darwin

# Xcode sets these for its own compiler; cargo must not see them.
unset SDKROOT LIBRARY_PATH
cargo fetch --locked --target "$TARGET" --quiet
tree="$(cargo tree --locked --offline -p photoscore -e normal --target "$TARGET" --prefix none -f '{p}|{l}|{r}')"
mkdir -p "$OUT"
TREE="$tree" RUST_DOC="$(rustc --print sysroot)/share/doc/rust" \
  python3 - "$OUT" "${CARGO_HOME:-$HOME/.cargo}/registry/src" <<'PYTHON'
import glob, os, re, shutil, sys

out, registry = sys.argv[1:]
rust_doc = os.environ['RUST_DOC']
apache = f'{rust_doc}/licenses/Apache-2.0.txt'
known = re.compile(r'(licen[sc]e|copying|unlicense|notice|third-?party-?notices)', re.I)
texts, missing, crates = {}, [], set()  # texts: license text -> the libraries that have it
for line in os.environ['TREE'].splitlines():
    line = line.replace(' (*)', '').replace(' (proc-macro)', '')
    # Our own crates have a folder behind their name.
    if re.match(r'\S+ v', line) and ' (/' not in line:
        crates.add(line)
if not crates:
    missing.append('cargo tree named no library at all')
for crate in sorted(crates):
    title, license, source = crate.split('|')
    name, version = title.split(' v')
    folder = glob.glob(f'{registry}/*/{name}-{version}')
    if not folder:
        missing.append(f'{title}: its source is not in the cargo registry')
        continue
    files = sorted(e.path for e in os.scandir(folder[0]) if e.is_file() and known.match(e.name))
    # These come without a file: the license named in their Cargo.toml applies.
    if not files and license == 'MPL-2.0':
        files = ['scripts/windows/licenses/MPL-2.0.txt']
    if not files and 'Apache-2.0' in license:
        files = [apache]
    if not files:
        missing.append(f'{title} ({license}) has no license text')
    for file in files:
        if not os.path.isfile(file) or not os.path.getsize(file):
            missing.append(f'{title}: {file} is missing or empty')
            continue
        with open(file, encoding='utf-8-sig', errors='replace') as f:
            text = f.read().replace('\r\n', '\n').strip()
        names = texts.setdefault(text, [])
        label = f'{name} {version} ({license}), {source}'
        if label not in names:
            names.append(label)
library = f'{rust_doc}/COPYRIGHT-library.html'
if not os.path.isfile(library):
    missing.append(f'{library} is missing (rustup component add rust-docs)')
if missing:
    sys.exit('\n'.join(['error: license texts are missing:', *missing]))

line = '=' * 78
head = '''MySynology Photos for Mac. Author: Sahil Agnihotri.
Copyright (c) 2026 Sahil Agnihotri. Its own license (MIT) is in MySynologyPhotos.txt.

It contains the libraries below. Each block names the
libraries and then their license. The source of a library is at the address
behind its name. The Rust standard library is in RustStandardLibrary.html.
SQLite comes from sqlite.org and is in the public domain.
'''
with open(f'{out}/ThirdPartyNotices.txt', 'w', encoding='utf-8') as f:
    f.write(head)
    for text, names in texts.items():
        f.write('\n' + '\n'.join([line, *names, line, '', text, '']))
shutil.copyfile(library, f'{out}/RustStandardLibrary.html')
shutil.copyfile('LICENSE', f'{out}/MySynologyPhotos.txt')
print(f'License texts: {len(crates)} crates, {len(texts)} different texts')
PYTHON
