# linux-packages: Fedora package, man page, icon

- Plain Fedora 44 and 45, measured with libvlc and heif-dec: H.264, AV1, VP9, MPEG-4, MPEG-2 and MJPEG play, AVIF opens. HEVC videos give no picture and HEIC does not decode. With `libheif-freeworld` and `libavcodec-freeworld` of RPM Fusion both work.
- With RPM Fusion enabled before the install, dnf still brings only one of these two recommended packages, so `linux.md` tells users to install both by name.
- Libraries are required by soname, because OpenSSL 3 is in `openssl-libs` up to Fedora 44 and in `openssl3-libs` from 45.
- `rpmbuild` finds dependencies only in files with the executable bit. Ours have mode 644, so `package.sh` runs `elfdeps` on a copy.
- rpm takes every word of a Recommends line as a package. A comment that lost its `#` got in this way; `package.sh` refuses it now.
- `rpm -K` says "SIGNATURES NOT OK" for our package, because it is not signed. `dnf install` of the file works and only warns.
- The images of Fedora and Ubuntu leave out man pages and documentation. `test-package.sh` turns that off, and calls `man.REAL` on Ubuntu, where `man` is only a note.
- Each `docker.sh` run downloads Rust 1.97.1 again: `rust-toolchain.toml` pins it, and the image has only the stable one.
- The first test in a loaded machine showed videos with 0 pictures. Wait for pictures, not for a fixed time.
