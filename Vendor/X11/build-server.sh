#!/bin/sh
set -eu

# Usage: sh build-server.sh /absolute/path/to/xorg-prefix /absolute/path/to/build-directory
# The prefix supplies the upstream development libraries, headers, and pkg-config data.
prefix=$1
build=$2
vendor=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
revision=0f7f5eb17c2e22528ecd2cf7feff11da85c7dcbc
checksum=36db027489d6370ec5b1b6d07c8155c547193c2a6914fd617eb4311fb029257f
mkdir -p "$build/source"
curl -fsSL "https://codeload.github.com/XQuartz/xorg-server/tar.gz/$revision" -o "$build/xserver.tar.gz"
printf '%s  %s\n' "$checksum" "$build/xserver.tar.gz" | shasum -a 256 -c -
tar -xzf "$build/xserver.tar.gz" -C "$build/source" --strip-components=1
patch -d "$build/source" -p1 < "$vendor/lock-explicit-display.patch"
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig:$prefix/share/pkgconfig"
export MACOSX_DEPLOYMENT_TARGET=14.0
for arch in arm64 x86_64; do
    export CC="/usr/bin/clang -arch $arch" CXX="/usr/bin/clang++ -arch $arch"
    meson setup "$build/$arch" "$build/source" \
        -Dxorg=false -Dxquartz=false -Dxnest=false -Dxephyr=false -Dxvfb=true -Dglx=false \
        -Dxdmcp=false -Dxdm-auth-1=false -Dsecure-rpc=false -Dxcsecurity=true \
        -Dmitshm=false -Ddri1=false -Ddri2=false -Ddri3=false -Ddrm=false \
        -Ddocs=false -Ddevel-docs=false -Ddocs-pdf=false -Dinput_thread=false \
        -Dxkb_bin_dir=. -Dxkb_output_dir=./keys -Ddefault_font_path=built-ins \
        --buildtype=release
    ninja -C "$build/$arch" hw/vfb/Xvfb
done
/usr/bin/lipo -create "$build/arm64/hw/vfb/Xvfb" "$build/x86_64/hw/vfb/Xvfb" -output "$build/Xvfb"
