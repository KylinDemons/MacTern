#!/bin/sh
set -eu

vendor=$(cd "$(dirname "$0")" && pwd)
archive=iperf-3.22.1.tar.gz
digest=de018b5252e2a7068c89fac8b35a295d83334f2b7814aa9532a2a8107b04a4a9
printf '%s  %s\n' "$digest" "$vendor/$archive" | /usr/bin/shasum -a 256 -c

stage=$(mktemp -d "${TMPDIR:-/tmp}/mactern-iperf3.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
sdk=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
clang=$(/usr/bin/xcrun --sdk macosx --find clang)
jobs=$(/usr/sbin/sysctl -n hw.logicalcpu)

for arch in arm64 x86_64; do
    mkdir "$stage/$arch"
    (
        cd "$stage/$arch"
        /usr/bin/tar -xzf "$vendor/$archive" --strip-components=1
        CC="$clang -arch $arch -isysroot $sdk -mmacosx-version-min=14.0" \
            ./configure --disable-shared --enable-static --without-openssl
        /usr/bin/make clean
        /usr/bin/make -C src -j "$jobs" iperf3
    )
done

/usr/bin/lipo -create "$stage/arm64/src/iperf3" "$stage/x86_64/src/iperf3" -output "$stage/iperf3"
/usr/bin/strip -x "$stage/iperf3"
/usr/bin/codesign --force --sign - "$stage/iperf3"
/bin/cp "$stage/iperf3" "$vendor/iperf3"
