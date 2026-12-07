#!/bin/sh
set -eu

vendor="$SRCROOT/Vendor/RemoteShell"
contents="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
helpers="$contents/Helpers"
resources="$contents/Resources/RemoteShell"
stage=$(mktemp -d "$TARGET_TEMP_DIR/MacTernRemoteShell.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$helpers" "$resources"
# A cross-volume move would copy instead of atomically replacing the signed file.
if [ "$(/usr/bin/stat -f %d "$stage")" != "$(/usr/bin/stat -f %d "$helpers")" ]; then
    printf '%s\n' 'error: Remote Shell staging and app helpers must be on the same volume for atomic replacement.' >&2
    exit 1
fi
/usr/bin/tar -xzf "$vendor/runtime.tar.gz" -C "$stage"

identity=${EXPANDED_CODE_SIGN_IDENTITY:--}
set -- mosh-client ssh ssh-keygen ssh-sk-helper scp
for tool in "$@"; do
    binary="$stage/bin/$tool"
    if [ "$identity" = "-" ]; then
        /usr/bin/codesign --force --sign - "$binary"
    else
        /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$binary"
    fi
done
for tool in "$@"; do
    /bin/mv -f "$stage/bin/$tool" "$helpers/$tool"
done
/bin/cp "$stage/ThirdPartyNotices.txt" "$resources/ThirdPartyNotices.txt"
set -- README.md SHA256SUMS build-runtime.sh
while read -r digest source; do
    set -- "$@" "$source"
done < "$vendor/SHA256SUMS"
COPYFILE_DISABLE=1 /usr/bin/tar -cf "$resources/CorrespondingSource.tar" -C "$vendor" "$@"
