#!/bin/sh
set -eu

usage() {
    cat <<'EOF'
Usage: ./scripts/package-dmg.sh

Build a Universal 2 Release archive and create a DMG in .build/release/.
Requires Xcode and Python 3.9 or later with pip. Packaging tools are installed
into a temporary directory using the pinned requirements in scripts/dmg/.

The default output is an ad hoc-signed app in a DMG for local preview.
To build an ad hoc-signed release with Sparkle updates, run

  MACTERN_SPARKLE_BIN='/path/to/Sparkle/bin' ./scripts/package-dmg.sh

To create a Developer ID-signed and notarized DMG, run

  MACTERN_SIGNING_IDENTITY='Developer ID Application: Name (TEAMID)' \
  MACTERN_NOTARY_PROFILE='your-notarytool-keychain-profile' \
  MACTERN_SPARKLE_BIN='/path/to/Sparkle/bin' \
  ./scripts/package-dmg.sh

Both release modes use the Sparkle key in your Keychain (account "mactern").
Prepare the Universal SPICE runtime as described in Vendor/SPICE/README.md.
Put previous, published Sparkle-enabled DMGs in .build/release/update-history/
to generate delta updates.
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
sparkle_bin=${MACTERN_SPARKLE_BIN:-}
suffix=-Preview
set -- -project MacTern.xcodeproj -scheme MacTern -configuration Release \
    -destination 'generic/platform=macOS' 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO

if [ -n "$signing_identity" ] || [ -n "$notary_profile" ]; then
    case $signing_identity in
        'Developer ID Application: '*) ;;
        *) fail 'Set MACTERN_SIGNING_IDENTITY to a Developer ID Application identity.' ;;
    esac
    [ -n "$notary_profile" ] || fail 'Set MACTERN_NOTARY_PROFILE to a notarytool Keychain profile.'
    [ -n "$sparkle_bin" ] || fail 'Set MACTERN_SPARKLE_BIN to create a notarized update release.'
    if ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/awk -v identity="$signing_identity" '
        index($0, "\"" identity "\"") { found = 1 }
        END { exit !found }
    '; then
        fail 'The Developer ID Application identity is unavailable in the Keychain.'
    fi
    team_id=${signing_identity##*(}
    team_id=${team_id%)}
    set -- "$@" "CODE_SIGN_IDENTITY=$signing_identity" "DEVELOPMENT_TEAM=$team_id" \
        'OTHER_CODE_SIGN_FLAGS=--timestamp'
else
    set -- "$@" CODE_SIGN_ENTITLEMENTS=MacTern.xcodeproj/AdHoc.entitlements
fi

public_key=
if [ -n "$sparkle_bin" ]; then
    [ -x "$sparkle_bin/generate_keys" ] && [ -x "$sparkle_bin/generate_appcast" ] &&
        [ -x "$sparkle_bin/sign_update" ] ||
        fail 'Set MACTERN_SPARKLE_BIN to the bin directory of the matching Sparkle distribution.'
    sparkle_bin=$(CDPATH='' cd -- "$sparkle_bin" && pwd -P)
    public_key=$("$sparkle_bin/generate_keys" --account mactern -p) ||
        fail 'Create or restore the MacTern Sparkle key with generate_keys --account mactern.'
    suffix=
fi
set -- "$@" "MACTERN_UPDATE_PUBLIC_KEY=$public_key"

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$repo_root"
output_dir="$repo_root/.build/release"
spice_runtime="$repo_root/.build/mactern-spice/universal/runtime"
if [ -n "$sparkle_bin" ] || [ -d "$spice_runtime" ]; then
    python3 Vendor/SPICE/verify-runtime.py "$spice_runtime/Frameworks"
fi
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
if [ -d "$spice_runtime" ]; then
    printf 'Embedding and signing the Universal SPICE runtime…\n'
    /bin/sh Vendor/SPICE/package-runtime.sh "$app" "$spice_runtime" "${signing_identity:--}"
fi
info="$app/Contents/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info")
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info")
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")
image_name="MacTern-$version-Universal$suffix.dmg"
image="$stage/$image_name"
if [ -n "$public_key" ]; then
    embedded_key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$info")
    [ "$embedded_key" = "$public_key" ] || fail 'The app does not embed the expected Sparkle public key.'
    [ ! -e "$output_dir/$image_name" ] || fail "$image_name already exists. Use a new release version."
fi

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
if [ -d "$spice_runtime" ]; then
    python3 Vendor/SPICE/verify-runtime.py "$mounted_app/Contents/Frameworks/MacTernSPICE"
fi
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

if [ -n "$public_key" ]; then
    printf 'Generating the signed Sparkle appcast and delta updates…\n'
    update_stage="$stage/updates"
    mkdir "$update_stage"
    # generate_appcast may move older archives, so give it disposable copies.
    for previous in "$output_dir/update-history"/MacTern-*-Universal.dmg; do
        [ -f "$previous" ] || continue
        [ "${previous##*/}" != "$image_name" ] ||
            fail "The update history already contains $image_name. Bump both version and build number."
        cp -p "$previous" "$update_stage/"
    done
    ln "$image" "$update_stage/$image_name"
    release_url="https://github.com/KylinDemons/MacTern/releases"
    download_prefix="$release_url/download/v$version/"
    "$sparkle_bin/generate_appcast" --account mactern --versions "$build" \
        --download-url-prefix "$download_prefix" --link "$release_url/tag/v$version" "$update_stage"

    # Check the generated feed before moving any assets to the release directory.
    "$sparkle_bin/sign_update" --account mactern --verify "$update_stage/appcast.xml"
    python3 scripts/check-update-feed.py "$update_stage/appcast.xml" "$build" "$download_prefix" "$image_name"
    update_output="$output_dir/updates/v$version"
    mkdir -p "$(dirname "$update_output")"
    mkdir "$update_output" || fail "Update assets already exist at $update_output."
    for asset in "$update_stage"/appcast.xml "$update_stage"/*.delta; do
        [ -f "$asset" ] || continue
        mv "$asset" "$update_output/"
    done
    printf 'Created update assets in %s\n' "$update_output"
fi

mv -f "$image" "$output_dir/$image_name"
printf 'Created %s\n' "$output_dir/$image_name"
