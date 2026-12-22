#!/bin/sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
app=${1:?Pass the MacTern.app path.}
runtime=${2:?Pass the prepared SPICE runtime directory.}
identity=${3:?Pass a signing identity or - for ad hoc signing.}
info="$app/Contents/Info.plist"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")" = com.mactern.MacTern ]
[ -f "$runtime/Frameworks/libMacTernSPICE.dylib" ]
renderer=CocoaSpice_CocoaSpiceRenderer.bundle
[ -f "$runtime/Resources/$renderer/Contents/Resources/default.metallib" ]
[ -d "$runtime/Resources/SPICE-Licenses" ]

frameworks="$app/Contents/Frameworks/MacTernSPICE"
resources="$app/Contents/Resources"
rm -rf "$frameworks" "$resources/$renderer" "$resources/SPICE-Licenses"
/usr/bin/ditto "$runtime/Frameworks" "$frameworks"
/usr/bin/ditto "$runtime/Resources/$renderer" "$resources/$renderer"
/usr/bin/ditto "$runtime/Resources/SPICE-Licenses" "$resources/SPICE-Licenses"

# Only register .vv in bundles that contain the SPICE runtime.
/usr/bin/python3 - "$info" "$here/DocumentTypes.plist" <<'PY'
import plistlib
import sys
from pathlib import Path

info_path, document_types = map(Path, sys.argv[1:])
info = plistlib.loads(info_path.read_bytes())
for key, value in plistlib.loads(document_types.read_bytes()).items():
    if isinstance(value, list):
        entries = info.setdefault(key, [])
        entries.extend(entry for entry in value if entry not in entries)
    else:
        info[key] = value
info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
PY

set -- --force --sign "$identity"
if [ "$identity" != - ]; then
    set -- "$@" --timestamp --options runtime
fi
for component in "$frameworks"/*.framework "$frameworks"/*.dylib "$resources/$renderer"; do
    /usr/bin/codesign "$@" "$component"
done
/usr/bin/codesign "$@" --preserve-metadata=identifier,entitlements,flags "$app"
/usr/bin/codesign --verify --deep --strict "$app"
