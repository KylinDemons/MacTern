#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
stage="$here/../../.build/mactern-spice"
revision=df9073f5a941a6f6954663708439c068dcceed94
universal=false

case $# in
    0)
        if [ "$(uname -m)" != arm64 ]; then
            echo 'The default Debug sysroot is available for Apple Silicon only.' >&2
            exit 1
        fi
        ;;
    2)
        universal=true
        arm_sysroot=$(cd "$1" && pwd -P)
        intel_sysroot=$(cd "$2" && pwd -P)
        openssl=$(cd "$stage/openssl" && pwd -P)
        [ -f "$openssl/libcrypto.3.dylib" ] && [ -f "$openssl/libssl.3.dylib" ] || {
            echo 'Build the Universal OpenSSL libraries with build-openssl.sh first.' >&2
            exit 1
        }
        stage="$stage/universal"
        ;;
    *) echo 'Usage: prepare-runtime.sh [arm64-sysroot x86_64-sysroot]' >&2; exit 2 ;;
esac

mkdir -p "$stage"
stage=$(cd "$stage" && pwd -P)
source="$stage/source"
if [ ! -d "$source/.git" ]; then
    git clone --quiet --depth 1 --branch v0.1.9 https://github.com/Ching367436/spice-mac.git "$source"
fi
[ "$(git -C "$source" rev-parse HEAD)" = "$revision" ]

upstream="$source/Sources/SpiceMac"
target="$source/Sources/MacTernSPICE"
mkdir -p "$target"
cp "$here/Package.swift" "$source/Package.swift"
cp "$here/Console.swift" "$target/Console.swift"
cp "$here/Clipboard.swift" "$target/Clipboard.swift"
cp "$here/ConnectionForm.swift" "$target/ConnectionForm.swift"
sed -e 's/^import CocoaSpice$/import CocoaSpiceNoUsb/' -e '/^import SpiceController$/d' \
    "$upstream/SpiceDisplayView.swift" > "$target/SpiceDisplayView.swift"
patch -d "$target" -p1 < "$here/display-zoom.patch"
patch -d "$target" -p1 < "$here/display-files.patch"
rm -f "$target/SpiceDisplayView.swift.orig"
sed 's/^import CocoaSpice$/import CocoaSpiceNoUsb/' \
    "$source/Packages/SpiceController/Sources/SpiceController/SpiceInputRouter.swift" > "$target/SpiceInputRouter.swift"

# Keep TLS verification failures distinct from ticket rejection. Reset the two
# files from the pinned source before applying the patch on every run.
bridge=ThirdParty/CocoaSpice/Sources/CocoaSpice
git -C "$source" show "HEAD:$bridge/CSConnection.m" > "$source/$bridge/CSConnection.m"
git -C "$source" show "HEAD:$bridge/include/CSConnectionDelegate.h" > "$source/$bridge/include/CSConnectionDelegate.h"
patch -d "$source" -p1 < "$here/connection-errors.patch"
git -C "$source" show "HEAD:$bridge/include/CSConnection.h" > "$source/$bridge/include/CSConnection.h"
git -C "$source" show "HEAD:$bridge/CSSession.m" > "$source/$bridge/CSSession.m"
patch -d "$source" -p1 < "$here/session-media.patch"
cp "$here/FileSharingBridge.inc" "$source/$bridge/FileSharingBridge.inc"
patch -d "$source" -p1 < "$here/file-sharing.patch"
rm -f "$source/$bridge/CSConnection.m.orig" "$source/$bridge/CSSession.m.orig"
git -C "$source" show HEAD:ThirdParty/CocoaSpice/Package.swift | \
    sed 's/\.process("CSShaders.metal")/.copy("CSShaders.metal")/' > "$source/ThirdParty/CocoaSpice/Package.swift"

cd "$source"
if "$universal"; then
    build_slice() {
        local arch=$1 sysroot=$2
        export MACTERN_SPICE_SYSROOT="$sysroot"
        set -- --triple "$arch-apple-macosx14.0" --configuration release --scratch-path "$stage/build-$arch"
        swift build "$@" --product MacTernSPICE >&2
        swift build "$@" --show-bin-path
    }
    products=$(build_slice arm64 "$arm_sysroot")
    intel_products=$(build_slice x86_64 "$intel_sysroot")
    arm_frameworks="$arm_sysroot/Frameworks"
else
    unset MACTERN_SPICE_SYSROOT
    if [ ! -f Frameworks/gstreamer-1.0/libgstcoreelements.a ]; then
        bash scripts/fetch-sysroot.sh
    fi
    swift build --product MacTernSPICE
    products=$(swift build --show-bin-path)
    arm_frameworks="$source/Frameworks"
fi
shaders="$source/ThirdParty/CocoaSpice/Sources/CocoaSpiceRenderer"
metal_toolchain=$(xcodebuild -showComponent MetalToolchain | sed -n 's/^Toolchain Identifier: //p')
if [ -z "$metal_toolchain" ]; then
    echo 'Install the Metal Toolchain with xcodebuild -downloadComponent MetalToolchain.' >&2
    exit 1
fi
work=$(mktemp -d "$stage/.runtime.XXXXXX")
trap 'rm -rf "$work"' EXIT
runtime="$work/runtime"
mkdir -p "$runtime/Frameworks" "$runtime/Resources"
xcrun --toolchain "$metal_toolchain" -sdk macosx metal -I "$shaders" -mmacosx-version-min=14.0 \
    -c "$shaders/CSShaders.metal" -o "$work/CSShaders.air"
xcrun --toolchain "$metal_toolchain" -sdk macosx metallib "$work/CSShaders.air" -o "$work/default.metallib"
if "$universal"; then
    lipo -create "$products/libMacTernSPICE.dylib" "$intel_products/libMacTernSPICE.dylib" \
        -output "$runtime/Frameworks/libMacTernSPICE.dylib"
else
    cp "$products/libMacTernSPICE.dylib" "$runtime/Frameworks/"
fi
renderer="$runtime/Resources/CocoaSpice_CocoaSpiceRenderer.bundle"
ditto "$products/CocoaSpice_CocoaSpiceRenderer.bundle" "$renderer"
cp "$work/default.metallib" "$renderer/Contents/Resources/"
rm -f "$renderer/Contents/Resources/CSShaders.metal"
notices="$runtime/Resources/SPICE-Licenses"
mkdir -p "$notices"
cp LICENSE "$notices/SpiceMac-LICENSE.txt"
cp ThirdParty/CocoaSpice/LICENSE "$notices/CocoaSpice-LICENSE.txt"

# Include every @rpath dependency of the dylib, recursively. The sysroot
# contains extra frameworks that are not needed by this target.
queue=("$products/libMacTernSPICE.dylib")
for (( index=0; index<${#queue[@]}; index++ )); do
    binary=${queue[index]}
    deps=$(otool -arch arm64 -L "$binary")
    while IFS= read -r dependency; do
        name=${dependency%%/*}
        [ ! -d "$runtime/Frameworks/$name" ] || continue
        ditto "$arm_frameworks/$name" "$runtime/Frameworks/$name"
        if "$universal"; then
            lipo -create "$arm_frameworks/$dependency" "$intel_sysroot/Frameworks/$dependency" \
                -output "$(realpath "$runtime/Frameworks/$dependency")"
        fi
        queue+=("$arm_frameworks/$dependency")
    done < <(printf '%s\n' "$deps" | awk 'index($1, "@rpath/") == 1 && index($1, ".framework/") {print substr($1, 8)}')
done

if "$universal"; then
    # The pinned UTM sysroots link spice-gtk against the 1.1 framework names.
    # Relocate those imports to the bundled OpenSSL 3 shared libraries.
    spice_client="$runtime/Frameworks/spice-client-glib-2.0.8.framework/Versions/A/spice-client-glib-2.0.8"
    install_name_tool \
        -change @rpath/ssl.1.1.framework/Versions/A/ssl.1.1 @rpath/libssl.3.dylib \
        -change @rpath/crypto.1.1.framework/Versions/A/crypto.1.1 @rpath/libcrypto.3.dylib \
        "$spice_client"
    rm -rf "$runtime/Frameworks/ssl.1.1.framework" "$runtime/Frameworks/crypto.1.1.framework"
    cp "$openssl/libcrypto.3.dylib" "$openssl/libssl.3.dylib" "$runtime/Frameworks/"
    cp "$openssl/OPENSSL-LICENSE.txt" "$notices/"
    cp licenses/LGPL-2.1.txt licenses/BSD-3-Clause.txt licenses/MIT.txt "$notices/"
    cp "$here/Runtime-Notices.txt" "$notices/"
    python3 "$here/verify-runtime.py" "$runtime/Frameworks"
else
    cp THIRD-PARTY-LICENSES.txt "$notices/Runtime-LICENSES.txt"
fi
if [ -d "$stage/runtime" ]; then
    mv "$stage/runtime" "$work/previous-runtime"
fi
mv "$runtime" "$stage/runtime"
printf 'Prepared SPICE runtime at %s\n' "$stage/runtime"
