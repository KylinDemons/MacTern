#!/bin/sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
app=${1:?Pass the Build/Products/Debug/MacTern.app path from the shared scheme.}
case "$app" in
    */Build/Products/Debug/MacTern.app) ;;
    *) echo 'Expected the in-place Xcode Debug product.' >&2; exit 1 ;;
esac
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = com.mactern.MacTern ]

runtime=${2:-"$here/../../.build/mactern-spice/runtime"}
/bin/sh "$here/package-runtime.sh" "$app" "$runtime" -
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
