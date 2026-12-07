#!/bin/sh
set -eu

vendor="$SRCROOT/Vendor/RemoteShell"
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helpers="$contents/Helpers"
resources="$contents/Resources/RemoteShell"
stage=$(mktemp -d "$TARGET_TEMP_DIR/MacTernRemoteShell.XXXXXX")
trap 'rm -rf "$stage"' EXIT HUP INT TERM
mkdir -p "$helpers" "$resources"
/usr/bin/tar -xzf "$vendor/runtime.tar.gz" -C "$stage"

identity=${EXPANDED_CODE_SIGN_IDENTITY:--}
for tool in mosh-client ssh ssh-keygen ssh-sk-helper scp; do
    binary="$stage/bin/$tool"
    if [ "$identity" = "-" ]; then
        /usr/bin/codesign --force --sign - "$binary"
    else
        /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$binary"
    fi
    /bin/cp "$binary" "$helpers/$tool"
done
/bin/cp "$stage/ThirdPartyNotices.txt" "$resources/ThirdPartyNotices.txt"
set -- README.md SHA256SUMS build-runtime.sh
while read -r digest source; do
    set -- "$@" "$source"
done < "$vendor/SHA256SUMS"
COPYFILE_DISABLE=1 /usr/bin/tar -cf "$resources/CorrespondingSource.tar" -C "$vendor" "$@"
