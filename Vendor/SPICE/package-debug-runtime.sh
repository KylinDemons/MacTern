#!/bin/sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
app=${1:?Pass the Build/Products/Debug/MacTern.app path from the shared scheme.}
case "$app" in
    */Build/Products/Debug/MacTern.app) ;;
    *) echo 'Expected the in-place Xcode Debug product.' >&2; exit 1 ;;
esac
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" = com.mactern.MacTern ]
[ "$(uname -m)" = arm64 ]

runtime="$here/../../.build/mactern-spice/runtime"
[ -f "$runtime/Frameworks/libMacTernSPICE.dylib" ]

frameworks="$app/Contents/Frameworks/MacTernSPICE"
resources="$app/Contents/Resources"
/usr/bin/ditto "$runtime/Frameworks" "$frameworks"
/usr/bin/ditto "$runtime/Resources/CocoaSpice_CocoaSpiceRenderer.bundle" "$resources/CocoaSpice_CocoaSpiceRenderer.bundle"
/usr/bin/ditto "$runtime/Resources/SPICE-Licenses" "$resources/SPICE-Licenses"

for framework in "$frameworks"/*.framework; do
    /usr/bin/codesign --force --sign - "$framework"
done
/usr/bin/codesign --force --sign - "$frameworks/libMacTernSPICE.dylib"
/usr/bin/codesign --force --sign - "$resources/CocoaSpice_CocoaSpiceRenderer.bundle"

# Register .vv only in Debug products where the native runtime was installed.
/usr/bin/python3 - "$app/Contents/Info.plist" "$here/DocumentTypes.plist" <<'PY'
import plistlib
import sys
from pathlib import Path

info_path = Path(sys.argv[1])
info = plistlib.loads(info_path.read_bytes())
declarations = plistlib.loads(Path(sys.argv[2]).read_bytes())
for key, entries in declarations.items():
    if not isinstance(entries, list):
        info[key] = entries
        continue
    existing_entries = info.setdefault(key, [])
    for entry in entries:
        if entry not in existing_entries:
            existing_entries.append(entry)
info_path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
PY
/usr/bin/codesign --force --sign - --preserve-metadata=identifier,entitlements,flags "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
