# Build and test environment of the Linux app. scripts/linux/docker.sh makes and
# uses it. Ubuntu 22.04 on purpose: a program built against its older glibc also
# runs on newer systems.
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl git pkg-config rsync python3 libicu70 dpkg-dev lintian rpm librsvg2-bin desktop-file-utils \
      xvfb openbox xdotool x11-utils imagemagick dbus dbus-x11 gnome-keyring libsecret-1-0 libsecret-tools \
      libvlc5 vlc-plugin-base libheif1 libheif-examples fontconfig fonts-dejavu-core libx11-6 libice6 libsm6 xdg-utils \
      libxext6 libxi6 libxrandr2 libxcursor1 libgl1 \
 && rm -rf /var/lib/apt/lists/*
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo DOTNET_ROOT=/opt/dotnet \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 \
    PATH=/opt/cargo/bin:/opt/dotnet:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# The Rust that rust-toolchain.toml names, with its components and targets, and no other.
COPY rust-toolchain.toml /opt/rust/
RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --default-toolchain none \
 && cd /opt/rust && rustup toolchain install \
 && chmod -R a+rwX /opt/rustup /opt/cargo
# The SDK that the Windows app is built with, and the .NET that both apps run on.
RUN curl -fsSL https://dot.net/v1/dotnet-install.sh -o /tmp/dotnet-install.sh \
 && bash /tmp/dotnet-install.sh --channel 11.0 --install-dir /opt/dotnet \
 && bash /tmp/dotnet-install.sh --channel 10.0 --runtime dotnet --install-dir /opt/dotnet \
 && rm /tmp/dotnet-install.sh
# Not as root: root ignores file permissions, and the tests check them.
RUN useradd -m dev && mkdir -p /work /opt/cargo/registry /home/dev/.nuget \
 && chown -R dev /work /opt/cargo /opt/rustup /home/dev/.nuget
USER dev
