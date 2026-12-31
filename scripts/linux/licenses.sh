#!/usr/bin/env bash
# Collects the license texts of everything the Linux app is delivered with.
# Output: <app folder>/licenses with ThirdPartyNotices.txt (libraries of the core,
# NuGet packages, .NET, the font), RustStandardLibrary.html and MySynologyPhotos.txt.
# package.sh runs it. It stops when a library has no text, so a new dependency
# cannot get into the package without one. Libraries of the system that the
# package only depends on are not in it.
# Usage: scripts/linux/licenses.sh [<app folder>]     default: build/linux/app
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/shared/common.sh
load_cargo_env
APP="${1:-build/linux/app}"
TARGET=x86_64-unknown-linux-gnu
ASSETS=build/linux/dotnet/obj/MySynologyPhotos.Linux/project.assets.json
[ -f "$APP/MySynologyPhotos.deps.json" ] && [ -f "$ASSETS" ] || scripts/linux/build.sh release

cargo fetch --locked --target "$TARGET" --quiet
tree="$(cargo tree --locked -p photoscore -e normal --target "$TARGET" --prefix none -f '{p}|{l}|{r}')"
rm -rf "$APP/licenses"
mkdir -p "$APP/licenses"
TREE="$tree" RUST_DOC="$(rustc --print sysroot)/share/doc/rust" \
  python3 - "$APP" "$ASSETS" "${CARGO_HOME:-$HOME/.cargo}/registry/src" <<'PYTHON'
import glob, json, os, re, shutil, sys

app, assets_file, registry = sys.argv[1:]
rust_doc = os.environ['RUST_DOC']
shared, own = 'scripts/windows/licenses', 'platforms/linux/package/licenses'
apache = f'{rust_doc}/licenses/Apache-2.0.txt'
texts, missing = {}, []  # license text -> names of the libraries that come with it


def add(name, files):
    for file in files:
        if not os.path.isfile(file) or not os.path.getsize(file):
            missing.append(f'{name}: {file} is missing or empty')
            continue
        with open(file, encoding='utf-8-sig', errors='replace') as f:
            text = f.read().replace('\r\n', '\n').strip()
        names = texts.setdefault(text, [])
        if name not in names:
            names.append(name)


def find(folder):
    known = re.compile(r'(licen[sc]e|copying|unlicense|notice|third-?party-?notices)', re.I)
    return sorted(e.path for e in os.scandir(folder) if e.is_file() and known.match(e.name))


# Libraries of the core. Our own crates have a folder behind their name.
crates = set()
for line in os.environ['TREE'].splitlines():
    line = line.replace(' (*)', '').replace(' (proc-macro)', '')
    if re.match(r'\S+ v', line) and ' (/' not in line:
        crates.add(line)
for crate in sorted(crates):
    title, license, source = crate.split('|')
    name, version = title.split(' v')
    folder = glob.glob(f'{registry}/*/{name}-{version}')
    if not folder:
        missing.append(f'{title}: its source is not in the cargo registry')
        continue
    files = find(folder[0])
    # These come without a file: the license named in their Cargo.toml applies.
    if not files and license == 'MPL-2.0':
        files = [f'{shared}/MPL-2.0.txt']
    if not files and 'Apache-2.0' in license:
        files = [apache]
    if not files:
        missing.append(f'{title} ({license}) has no license text')
    add(f'{name} {version} ({license}), {source}', files)

# NuGet packages and .NET: everything that put a file into the app.
with open(assets_file) as f:
    packages_folder = next(iter(json.load(f)['packageFolders']))
with open(f'{app}/MySynologyPhotos.deps.json') as f:
    deps = json.load(f)
target = deps['targets'][deps['runtimeTarget']['name']]
kept = {  # packages without a text of their own
    'avalonia': [f'{own}/Avalonia.txt', apache],  # Apache: RichTextKit, inside Avalonia
    'microcom.runtime': [f'{own}/MicroCom.txt'],
    'tmds.dbus.protocol': [f'{own}/Tmds.DBus.txt'],
    'libvlcsharp': ['/usr/share/common-licenses/LGPL-2.1'],
}
notes = {'libvlcsharp': ', LGPL 2.1 or later, https://code.videolan.org/videolan/LibVLCSharp\n'
                        'You may replace LibVLCSharp.dll in the folder of the app by your own build.'}
known_files, packages = {'libphotoscore.so', 'MySynologyPhotos'}, 0
for package, content in target.items():
    files = {**content.get('runtime', {}), **content.get('native', {})}
    known_files |= {os.path.basename(file) for file in files}
    if deps['libraries'][package]['type'] == 'project' or not files:
        continue
    packages += 1
    name, version = re.sub(r'^runtimepack\.', '', package).split('/')
    key = name.lower()
    folder = os.path.join(packages_folder, key, version)
    if not os.path.isdir(folder):
        missing.append(f'{package}: {folder} is not there')
        continue
    found = find(folder) or kept.get('avalonia' if key.startswith('avalonia.') else key, [])
    if not found:
        missing.append(f'{package} has no license text')
    add(f'{name} {version}{notes.get(key, "")}', found)
    if key == 'avalonia.fonts.inter':
        add('Inter, the font of the app, https://github.com/rsms/inter', [f'{own}/Inter.txt'])

# A program file that no package accounts for would be delivered without a text.
for file in sorted(os.listdir(app)):
    if re.search(r'\.(dll|so[.0-9]*)$', file) and file not in known_files:
        missing.append(f'{file} comes from no known package')
if missing:
    sys.exit('\n'.join(['License texts are missing:', *missing]))

line = '=' * 78
head = '''MySynology Photos for Linux. Author: Sahil Agnihotri.
Copyright (c) 2026 Sahil Agnihotri. Its own license (MIT) is in MySynologyPhotos.txt.

It contains the libraries below. Each block names the
libraries and then their license. The source of a library is at the address
behind its name. The Rust standard library is in RustStandardLibrary.html.
The map comes from Natural Earth and SQLite from sqlite.org; both are in the
public domain.
'''
with open(f'{app}/licenses/ThirdPartyNotices.txt', 'w', encoding='utf-8') as f:
    f.write(head)
    for text, names in texts.items():
        f.write('\n' + '\n'.join([line, *names, line, '', text, '']))
shutil.copyfile(f'{rust_doc}/COPYRIGHT-library.html', f'{app}/licenses/RustStandardLibrary.html')
with open('LICENSE') as own_license, open(f'{app}/licenses/MySynologyPhotos.txt', 'w') as f:
    f.write(own_license.read())  # always with the line ends of Linux
print(f'License texts: {len(crates)} crates, {packages} packages, {len(texts)} different texts')
PYTHON
