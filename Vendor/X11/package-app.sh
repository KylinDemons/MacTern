#!/bin/sh
set -eu

vendor="$SRCROOT/Vendor/X11"
stage="$TARGET_TEMP_DIR/MacTernX11Runtime"
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helpers="$contents/Helpers"
frameworks="$contents/Frameworks"
resources="$contents/Resources/X11"

mkdir -p "$stage" "$helpers" "$frameworks" "$resources"
tar -xzf "$vendor/runtime.tar.gz" -C "$stage"
tar -czf "$stage/display-data.tar.gz" -C "$stage/keyboard" . -C "$stage" fonts

/usr/bin/clang -isysroot "$SDKROOT" -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET" \
    -arch arm64 -arch x86_64 -O2 -Wall -Wextra -Werror \
    -I "$vendor/include" "$vendor/WindowBridge.c" \
    "$stage/lib/libX11.6.dylib" "$stage/lib/libXcomposite.1.dylib" \
    "$stage/lib/libXdamage.1.dylib" "$stage/lib/libXtst.6.dylib" \
    -Wl,-rpath,@executable_path/../Frameworks -o "$stage/bin/MacTernX11"

identity=${EXPANDED_CODE_SIGN_IDENTITY:--}
for binary in "$stage"/bin/* "$stage"/lib/*.dylib; do
    if [ "$identity" = "-" ]; then
        /usr/bin/codesign --force --sign - "$binary"
    else
        /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$binary"
    fi
done
for binary in "$stage"/bin/*; do
    /bin/cp "$binary" "$helpers/${binary##*/}"
done
for binary in "$stage"/lib/*.dylib; do
    /bin/cp "$binary" "$frameworks/${binary##*/}"
done
/bin/cp "$stage/display-data.tar.gz" "$resources/display-data.tar.gz"
/bin/cp "$vendor/ThirdPartyNotices.txt" "$resources/ThirdPartyNotices.txt"
