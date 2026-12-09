#!/usr/bin/env bash

set -euo pipefail

: "${VERSION:=1.24.3b}"
: "${HOST_UID:=1000}"
: "${HOST_GID:=1000}"

# Install dependencies as root
if [[ "$(id -u)" -eq 0 ]]; then
    dnf install -y \
        git curl wget sudo shadow-utils \
        python3 python3-devel python3-pip python3.14 python3.14-devel \
        nodejs22 nodejs22-npm \
        nodejs22-bin nodejs22-npm-bin \
        gcc gcc-c++ make clang clang-devel llvm llvm-devel lld \
        nasm yasm m4 sccache cbindgen \
        gtk3-devel alsa-lib-devel \
        libcurl-devel dbus-devel \
        dbus-glib-devel libdrm-devel \
        pulseaudio-libs-devel \
        libX11-devel libXt-devel libxcb-devel \
        libuuid-devel mesa-libGL-devel \
        xorg-x11-server-Xvfb \
        openssl nss-tools \
        zip unzip tar xz zstd dos2unix rsync \
        rpm-build rpmdevtools \
        desktop-file-utils

    command -v llvm-config
    llvm-config --version
    command -v cbindgen
    cbindgen --version
    dnf clean all

    if ! getent group "$HOST_GID" >/dev/null; then
        groupadd -g "$HOST_GID" builder
    fi

    useradd -m \
        -u "$HOST_UID" \
        -g "$HOST_GID" \
        -s /bin/bash builder

    echo 'builder ALL=(ALL) NOPASSWD: ALL' \
        > /etc/sudoers.d/builder

    chmod 0440 /etc/sudoers.d/builder

    exec runuser -u builder -- \
        env VERSION="$VERSION" \
        bash /workspace/build.sh
fi

[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}b?$ ]] || { echo "Invalid Zen release tag: $VERSION" >&2; exit 1; }

cd "$HOME"

# Keep Mach and Surfer on a supported Python without replacing Fedora's system Python.
mkdir -p "$HOME/.local/zen-build-bin"
ln -sf /usr/bin/python3.14 "$HOME/.local/zen-build-bin/python3"
ln -sf /usr/bin/python3.14 "$HOME/.local/zen-build-bin/python"
export PATH="$HOME/.local/zen-build-bin:$PATH"
export MACH_PYTHON=/usr/bin/python3.14
python3 --version

# Download upstream source code
git clone \
    --depth 1 \
    --branch "$VERSION" \
    --recurse-submodules \
    https://github.com/zen-browser/desktop.git

cd desktop

git config --global user.name "Zen RPM Builder"
git config --global user.email "builder@localhost"

# Install the upstream Rust version
RUST_VERSION="$(sed -n \
    's/^channel *= *"\(.*\)"/\1/p' \
    rust-toolchain.toml)"

curl --proto '=https' --tlsv1.2 -fsSL \
    https://sh.rustup.rs \
    -o /tmp/rustup.sh

sh /tmp/rustup.sh \
    -y --default-toolchain "$RUST_VERSION"

export PATH="$HOME/.cargo/bin:$PATH"

# Configure the build
export SURFER_PLATFORM=linux
export SURFER_COMPAT=x86_64
export ZEN_RELEASE_BRANCH=release
export ZEN_GA_DISABLE_PGO=1
export ZEN_DISABLE_LTO=1
export CARGO_INCREMENTAL=0

# Install JavaScript dependencies
npm ci

# Configure Zen's build system
npm run surfer -- ci \
    --brand release \
    --display-version "$VERSION"

# Zen 1.25.1b's tagged patches fail to apply to Firefox 161.0.1.
# Use the official release's already-patched SOURCE archive for this version.
# The browser is still compiled locally; no upstream binaries are repackaged.
if [[ "$VERSION" == "1.25.1b" ]]; then
    source_archive="$HOME/zen.source.tar.zst"
    curl --proto '=https' --tlsv1.2 --fail --show-error --location \
        --retry 3 --retry-delay 5 \
        "https://github.com/zen-browser/desktop/releases/download/$VERSION/zen.source.tar.zst" \
        -o "$source_archive"
    mkdir -p engine
    tar --zstd -xf "$source_archive" -C engine
    rm "$source_archive"
    test -f engine/mach
    test -f engine/browser/base/content/browser-fullScreenAndPointerLock.js

    # Upstream source archives omit .git. Recreate a local checkout for Mach
    # and Surfer, which normally initialize one during the download step.
    git -C engine init -b zen_browser
    git -C engine add -A
    git -C engine commit -qm "Import official Zen $VERSION source"
else
    npm run download
    npm run import
    bash scripts/download-language-packs.sh
fi

# Bootstrap Mozilla's compiler and build tools
(
    cd engine
    ./mach --no-interactive bootstrap \
        --application-choice browser
)

# Select Mozilla's compiler if available
if [[ -x "$HOME/.mozbuild/clang/bin/clang" ]]; then
    export CC="$HOME/.mozbuild/clang/bin/clang"
    export CXX="$HOME/.mozbuild/clang/bin/clang++"
else
    export CC=clang
    export CXX=clang++
fi

# Compile and package the browser
# Prefer the matching Mozilla bootstrap toolchain when available.
if [[ -x "$HOME/.mozbuild/clang/bin/llvm-config" ]]; then
    export LLVM_CONFIG="$HOME/.mozbuild/clang/bin/llvm-config"
    export PATH="$HOME/.mozbuild/clang/bin:$PATH"
fi
export ZEN_RELEASE=1

# The official source archive already contains Zen's patches, but it does not
# include Surfer's local patch-count bookkeeping. Avoid the interactive prompt
# only for the archive-based build; keep normal validation for all other tags.
if [[ "$VERSION" == "1.25.1b" ]]; then
    npm run build -- --jobs 4 --skip-patch-check
else
    npm run build -- --jobs 4
fi

# Surfer can exit successfully without compiling (e.g. a dismissed prompt).
# Never continue to packaging unless the actual build outputs exist.
shopt -s nullglob
build_configs=(engine/obj-*/config.status)
if [[ "${#build_configs[@]}" -ne 1 ]]; then
    echo "Expected exactly one configured build directory after compilation" >&2
    exit 1
fi
build_dir="${build_configs[0]%/config.status}"
if [[ ! -x "$build_dir/dist/bin/zen" ]]; then
    echo "Zen executable is missing after compilation: $build_dir/dist/bin/zen" >&2
    exit 1
fi
shopt -u nullglob

npm run package

# Prepare RPM source files
rpmdev-setuptree

SOURCES="$HOME/rpmbuild/SOURCES"

RPM_VERSION="${VERSION%b}"

if [[ "$VERSION" == *b ]]; then
    RPM_VERSION="${RPM_VERSION}~b"
fi

cp dist/zen-*.tar.xz "$SOURCES/zen.tar.xz"

cp LICENSE "$SOURCES/LICENSE"

cp configs/branding/release/logo128.png \
    "$SOURCES/zen.png"

cp build/AppDir/zen.desktop \
    "$SOURCES/zen.desktop"

# Build the RPM
rpmbuild -bb \
    --define "zen_version $RPM_VERSION" \
    /workspace/zen-browser.spec

# Export the RPM
mkdir -p /workspace/out

cp "$HOME"/rpmbuild/RPMS/x86_64/*.rpm \
    /workspace/out/

ls -lh /workspace/out/
