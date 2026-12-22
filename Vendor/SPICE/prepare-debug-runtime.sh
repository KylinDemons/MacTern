#!/bin/bash
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
stage="$here/../../.build/mactern-spice"
source="$stage/source"
revision=df9073f5a941a6f6954663708439c068dcceed94

if [ "$(uname -m)" != arm64 ]; then
    echo 'The SPICE prototype runtime is available for Apple Silicon only.' >&2
    exit 1
fi

mkdir -p "$stage"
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
if [ ! -f Frameworks/gstreamer-1.0/libgstcoreelements.a ]; then
    bash scripts/fetch-sysroot.sh
fi
swift build --product MacTernSPICE
products=$(swift build --show-bin-path)
shaders="$source/ThirdParty/CocoaSpice/Sources/CocoaSpiceRenderer"
metal_toolchain=$(xcodebuild -showComponent MetalToolchain | sed -n 's/^Toolchain Identifier: //p')
if [ -z "$metal_toolchain" ]; then
    echo 'Install the Metal Toolchain with xcodebuild -downloadComponent MetalToolchain.' >&2
    exit 1
fi
xcrun --toolchain "$metal_toolchain" -sdk macosx metal -I "$shaders" -mmacosx-version-min=14.0 \
    -c "$shaders/CSShaders.metal" -o "$stage/CSShaders.air"
xcrun --toolchain "$metal_toolchain" -sdk macosx metallib "$stage/CSShaders.air" -o "$stage/default.metallib"
mkdir -p "$stage/runtime/Frameworks" "$stage/runtime/Resources"
cp "$products/libMacTernSPICE.dylib" "$stage/runtime/Frameworks/"
renderer="$stage/runtime/Resources/CocoaSpice_CocoaSpiceRenderer.bundle"
ditto "$products/CocoaSpice_CocoaSpiceRenderer.bundle" "$renderer"
cp "$stage/default.metallib" "$renderer/Contents/Resources/"
rm -f "$renderer/Contents/Resources/CSShaders.metal"
notices="$stage/runtime/Resources/SPICE-Licenses"
mkdir -p "$notices"
cp LICENSE "$notices/SpiceMac-LICENSE.txt"
cp ThirdParty/CocoaSpice/LICENSE "$notices/CocoaSpice-LICENSE.txt"
cp THIRD-PARTY-LICENSES.txt "$notices/Runtime-LICENSES.txt"

# Include every @rpath dependency of the dylib, recursively. The sysroot
# contains extra frameworks that are not needed by this target.
queue=("$products/libMacTernSPICE.dylib")
for (( index=0; index<${#queue[@]}; index++ )); do
    binary=${queue[index]}
    while IFS= read -r dependency; do
        name=${dependency%%/*}
        [ ! -d "$stage/runtime/Frameworks/$name" ] || continue
        ditto "Frameworks/$name" "$stage/runtime/Frameworks/$name"
        queue+=("Frameworks/$dependency")
    done < <(otool -L "$binary" | awk 'index($1, "@rpath/") == 1 && index($1, ".framework/") {print substr($1, 8)}')
done
