#!/bin/sh
set -eu

usage() {
    cat <<'EOF'
Usage: ./scripts/package-dmg.sh

Build a Universal 2 Release archive and create a DMG in .build/release/.
Requires Xcode and Python 3.9 or later with pip. Packaging tools are installed
into a temporary directory using the pinned requirements in scripts/dmg/.

The default output is an ad hoc-signed app in a DMG for local preview.
To create a Developer ID-signed and notarized DMG, run

  MACTERN_SIGNING_IDENTITY='Developer ID Application: Name (TEAMID)' \
  MACTERN_NOTARY_PROFILE='your-notarytool-keychain-profile' \
  ./scripts/package-dmg.sh

The signing identity and notarytool profile must already be in your Keychain.
EOF
}

fail() {
    printf 'error: %s\n' "$1" >&2
    exit 1
}

case ${1:-} in
    -h|--help) usage; exit 0 ;;
esac
[ "$#" -eq 0 ] || fail 'Expected no arguments. See --help.'
[ "$(uname -s)" = Darwin ] || fail 'Packaging requires macOS.'
command -v python3 >/dev/null || fail 'Install Python 3.9 or later with pip.'
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || fail 'Python 3.9 or later is required.'
python3 -m pip --version >/dev/null || fail 'pip is required for the selected Python 3.'

signing_identity=${MACTERN_SIGNING_IDENTITY:-}
notary_profile=${MACTERN_NOTARY_PROFILE:-}
suffix=-Preview
set -- -project MacTern.xcodeproj -scheme MacTern -configuration Release \
    -destination 'generic/platform=macOS' 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO

if [ -n "$signing_identity" ] || [ -n "$notary_profile" ]; then
    case $signing_identity in
        'Developer ID Application: '*) ;;
        *) fail 'Set MACTERN_SIGNING_IDENTITY to a Developer ID Application identity.' ;;
    esac
    [ -n "$notary_profile" ] || fail 'Set MACTERN_NOTARY_PROFILE to a notarytool Keychain profile.'
    if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/awk -v identity="$signing_identity" '
        index($0, "\"" identity "\"") { found = 1 }
        END { exit !found }
    '; then
        fail 'The Developer ID Application identity is unavailable in the Keychain.'
    fi
    team_id=${signing_identity##*(}
    team_id=${team_id%)}
    suffix=
    set -- "$@" "CODE_SIGN_IDENTITY=$signing_identity" "DEVELOPMENT_TEAM=$team_id" \
        'OTHER_CODE_SIGN_FLAGS=--timestamp'
fi

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$repo_root"
output_dir="$repo_root/.build/release"
mkdir -p "$output_dir"
stage=$(mktemp -d "$output_dir/.mactern-dmg.XXXXXX")
mount_dir="$stage/mount"
mounted=false

cleanup() {
    if "$mounted" && ! /usr/bin/hdiutil detach "$mount_dir"; then
        printf 'Could not detach the verification volume at %s\n' "$mount_dir" >&2
        return
    fi
    rm -rf "$stage"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

printf 'Building MacTern for arm64 and x86_64…\n'
archive="$stage/MacTern.xcarchive"
/usr/bin/xcodebuild "$@" -archivePath "$archive" archive
app="$archive/Products/Applications/MacTern.app"
info="$app/Contents/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")
image_name="MacTern-$version-Universal$suffix.dmg"
image="$stage/$image_name"

printf 'Rendering the background and creating the disk image…\n'
python3 -m pip --isolated install --disable-pip-version-check --only-binary=:all: \
    --target "$stage/python" --requirement scripts/dmg/requirements.txt
/usr/bin/xcrun swift -module-cache-path "$stage/swift-cache" scripts/dmg/background.swift "$stage"
PYTHONPATH="$stage/python" python3 -m dmgbuild -s scripts/dmg/settings.py \
    -D "app=$app" -D "background=$stage/background.png" MacTern "$image"

/usr/bin/hdiutil verify "$image"
mkdir "$mount_dir"
/usr/bin/hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount_dir" "$image"
mounted=true
mounted_app="$mount_dir/MacTern.app"
[ "$(readlink "$mount_dir/Applications")" = /Applications ] || fail 'The Applications drop link is invalid.'
architectures=$(/usr/bin/lipo -archs "$mounted_app/Contents/MacOS/$executable")
case $architectures in
    'arm64 x86_64'|'x86_64 arm64') ;;
    *) fail "Expected arm64 and x86_64 in the packaged app. Found $architectures." ;;
esac
/usr/bin/codesign --verify --deep --strict "$mounted_app"
/usr/bin/hdiutil detach "$mount_dir"
mounted=false

if [ -n "$signing_identity" ]; then
    printf 'Signing and notarizing the disk image…\n'
    /usr/bin/codesign --sign "$signing_identity" --timestamp --identifier "$bundle_id.dmg" "$image"
    /usr/bin/xcrun notarytool submit "$image" --keychain-profile "$notary_profile" --wait
    /usr/bin/xcrun stapler staple "$image"
    /usr/bin/xcrun stapler validate "$image"
    /usr/bin/codesign --verify "$image"
fi

mv -f "$image" "$output_dir/$image_name"
printf 'Created %s\n' "$output_dir/$image_name"
