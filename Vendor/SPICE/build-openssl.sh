#!/bin/bash
set -euo pipefail

[ "$#" -eq 2 ] || { echo 'Usage: build-openssl.sh source-tarball output-directory' >&2; exit 2; }

source_archive=$(realpath "$1")
mkdir -p "$2"
output=$(cd "$2" && pwd -P)
version=3.5.10
sha256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
printf '%s  %s\n' "$sha256" "$source_archive" | shasum -a 256 -c -

work=$(mktemp -d "$output/.openssl.XXXXXX")
trap 'rm -rf "$work"' EXIT
tar -xzf "$source_archive" -C "$work"
source_dir="$work/openssl-$version"

for arch in arm64 x86_64; do
    mkdir "$work/$arch"
    (
        cd "$work/$arch"
        export MACOSX_DEPLOYMENT_TARGET=14.0
        "$source_dir/Configure" "darwin64-$arch-cc" shared no-tests no-docs no-module \
            -mmacosx-version-min=14.0
        make -j"$(sysctl -n hw.logicalcpu)" build_libs
    ) >"$output/$arch.log" 2>&1 || { tail -n 30 "$output/$arch.log" >&2; exit 1; }
done

for name in libcrypto.3.dylib libssl.3.dylib; do
    lipo -create "$work/arm64/$name" "$work/x86_64/$name" -output "$work/$name"
    install_name_tool -id "@rpath/$name" "$work/$name"
done
crypto_install_name=$(otool -arch arm64 -L "$work/libssl.3.dylib" | awk '$1 ~ /\/libcrypto\.3\.dylib$/ {print $1}')
[ -n "$crypto_install_name" ]
install_name_tool -change "$crypto_install_name" @rpath/libcrypto.3.dylib "$work/libssl.3.dylib"

cp "$source_dir/LICENSE.txt" "$output/OPENSSL-LICENSE.txt"
mv "$work/libcrypto.3.dylib" "$work/libssl.3.dylib" "$output/"
