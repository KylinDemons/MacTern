#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 BUILD_DIRECTORY OUTPUT_ARCHIVE" >&2
    exit 2
fi

vendor=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
mkdir -p "$1"
work=$(CDPATH= cd -- "$1" && pwd -P)
if [ -n "$(ls -A "$work")" ]; then
    echo "Use an empty build directory: $work" >&2
    exit 2
fi
output=$(CDPATH= cd -- "$(dirname -- "$2")" && pwd -P)/$(basename -- "$2")
jobs=${JOBS:-$(sysctl -n hw.logicalcpu)}
cmake=$(command -v "${CMAKE:-cmake}")
pkgconf=$(command -v "${PKG_CONFIG:-pkg-config}")
sdk=$(xcrun --sdk macosx --show-sdk-path)
export MACOSX_DEPLOYMENT_TARGET=14.0 COPYFILE_DISABLE=1
export SDKROOT="$sdk"

(cd "$vendor" && /usr/bin/shasum -a 256 -c SHA256SUMS)

unpack() {
    /bin/mkdir -p "$2"
    /usr/bin/tar -xf "$vendor/Sources/$1" -C "$2" --strip-components 1
}

build_cmake_library() {
    source=$1
    build=$2
    shift 2
    "$cmake" -S "$source" -B "$build" -G 'Unix Makefiles' \
        -DCMAKE_INSTALL_PREFIX="$mosh_deps" -DCMAKE_PREFIX_PATH="$mosh_deps" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES='arm64;x86_64' \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_CXX_STANDARD=17 -DBUILD_SHARED_LIBS=OFF "$@"
    "$cmake" --build "$build" -j "$jobs"
    "$cmake" --install "$build"
}

mosh_deps="$work/mosh-deps"
unpack abseil-20260817.0.tar.gz "$work/abseil-src"
unpack protobuf-36.2.tar.gz "$work/protobuf-src"
unpack mosh-1.4.0.tar.gz "$work/mosh-src"
build_cmake_library "$work/abseil-src" "$work/abseil-build" -DABSL_PROPAGATE_CXX_STD=ON
build_cmake_library "$work/protobuf-src" "$work/protobuf-build" \
    -Dprotobuf_BUILD_TESTS=OFF -Dprotobuf_LOCAL_DEPENDENCIES_ONLY=ON

(
    cd "$work/mosh-src"
    flags="-arch arm64 -arch x86_64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
    PKG_CONFIG="$pkgconf --static" PKG_CONFIG_LIBDIR="$mosh_deps/lib/pkgconfig" PROTOC="$mosh_deps/bin/protoc" \
        CC=/usr/bin/clang CXX=/usr/bin/clang++ CFLAGS="-O2 $flags" CXXFLAGS="-O2 -std=c++17 $flags" LDFLAGS="$flags" \
        LIBS="-framework CoreFoundation" \
        ./configure --with-crypto-library=apple-common-crypto --disable-examples
    make -j "$jobs"
)

for arch in arm64 x86_64; do
    prefix="$work/libressl-$arch"
    crypto="$work/libressl-src-$arch"
    ssh="$work/ssh-src-$arch"
    unpack libressl-4.4.1.tar.gz "$crypto"
    unpack openssh-10.6p2.tar.gz "$ssh"
    (
        target=$arch
        if [ "$arch" = arm64 ]; then target=aarch64; fi
        flags="-arch $arch -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
        export CC=/usr/bin/clang CFLAGS="-O2 $flags" LDFLAGS="$flags"
        cd "$crypto"
        ./configure --host="$target-apple-darwin" --prefix="$prefix" --disable-shared --disable-tests
        make -j "$jobs" install
        cd "$ssh"
        ./configure --host="$target-apple-darwin" --prefix=/usr --sysconfdir=/etc/ssh --with-ssl-dir="$prefix" --without-pam
        make -j "$jobs" ssh ssh-keygen scp ssh-sk-helper
    )
done

stage="$work/runtime"
mkdir -p "$stage/bin"
cp "$work/mosh-src/src/frontend/mosh-client" "$stage/bin/"
for tool in ssh ssh-keygen scp ssh-sk-helper; do
    xcrun lipo -create "$work/ssh-src-arm64/$tool" "$work/ssh-src-x86_64/$tool" -output "$stage/bin/$tool"
done
for binary in "$stage"/bin/*; do
    architectures=$(xcrun lipo -archs "$binary")
    for architecture in arm64 x86_64; do
        case " $architectures " in
            *" $architecture "*) ;;
            *) echo "Missing $architecture slice: $binary" >&2; exit 1 ;;
        esac
    done
    /usr/bin/strip -S -x "$binary"
    /usr/bin/otool -arch all -L "$binary" | awk '
        /^[[:space:]]/ && $1 !~ /^\/(usr\/lib|System\/Library)\// {
            print "Non-system runtime dependency: " $1 > "/dev/stderr"; invalid = 1
        }
        END { exit invalid }'
done

{
    printf '%s\n' 'MacTern includes these independent command-line tools and their libraries.' \
        'The source and build instructions are in CorrespondingSource.tar.'
    for license in "Mosh:$work/mosh-src/COPYING" "OpenSSH:$work/ssh-src-arm64/LICENCE" \
        "LibreSSL:$work/libressl-src-arm64/COPYING" "Protocol Buffers:$work/protobuf-src/LICENSE" \
        "utf8_range:$work/protobuf-src/third_party/utf8_range/LICENSE" "Abseil:$work/abseil-src/LICENSE"; do
        printf '\n--- %s ---\n\n' "${license%%:*}"
        cat "${license#*:}"
    done
} > "$stage/ThirdPartyNotices.txt"
/usr/bin/tar -czf "$output" -C "$stage" bin ThirdPartyNotices.txt
