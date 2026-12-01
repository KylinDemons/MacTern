#!/usr/bin/env python3
"""Stage the compiled Xvfb and the X.Org tools/libraries in an app-relative archive."""
import argparse
from collections import deque
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parent
BRIDGE_LIBRARIES = ("libX11.6.dylib", "libXcomposite.1.dylib", "libXdamage.1.dylib", "libXtst.6.dylib")
CORE_FONTS = {"6x13", "6x13B", "7x13", "9x15", "10x20", "cursor"}


def run(*arguments):
    return subprocess.check_output(arguments, text=True)


def dependencies(binary):
    output = run("/usr/bin/otool", "-L", str(binary))
    return sorted(set(re.findall(r"^\s+(/[^\n]+?) \(compatibility version", output, re.M)))


def stage(prefix, server, destination):
    staging = Path(destination)
    for directory in ("bin", "lib"):
        (staging / directory).mkdir()
    binaries = [(server, "bin"), (prefix / "bin/xauth", "bin"), (prefix / "bin/xkbcomp", "bin")]
    binaries += [(prefix / "lib" / name, "lib") for name in BRIDGE_LIBRARIES]
    queue = deque(binaries)
    copied = set()
    while queue:
        source, folder = queue.popleft()
        key = (folder, source.name)
        if key in copied:
            continue
        copied.add(key)
        output = staging / folder / source.name
        arches = set(run("/usr/bin/lipo", "-archs", str(source)).split())
        supported = {"arm64", "x86_64"}
        if not supported <= arches:
            raise ValueError(f"Missing Universal 2 slice in {source.name}")
        if arches == supported:
            shutil.copyfile(source, output)
        else:
            run("/usr/bin/lipo", str(source), "-extract", "arm64", "-extract", "x86_64", "-output", str(output))
        output.chmod(0o755)
        edits = []
        for dependency in dependencies(source):
            path = Path(dependency)
            if path.is_relative_to(prefix / "lib"):
                queue.append((path, "lib"))
                replacement = "@loader_path/" + path.name if folder == "lib" else "@rpath/" + path.name
                edits.extend(("-change", dependency, replacement))
            elif not dependency.startswith(("/usr/lib/", "/System/Library/")):
                raise ValueError(f"Unbundled dependency of {source.name}: {dependency}")
        if folder == "lib":
            edits.extend(("-id", "@rpath/" + source.name))
        else:
            edits.extend(("-add_rpath", "@executable_path/../Frameworks"))
        run("/usr/bin/install_name_tool", *edits, str(output))
        run("/usr/bin/codesign", "--force", "--sign", "-", str(output))

    keyboard = prefix / "share/X11/xkb"
    (staging / "keyboard").mkdir()
    for folder in ("compat", "geometry", "keycodes", "rules", "symbols", "types"):
        shutil.copytree(keyboard / folder, staging / "keyboard" / folder, symlinks=True)
    fonts = prefix / "share/fonts/misc"
    (staging / "fonts").mkdir()
    names = {name + ".pcf.gz" for name in CORE_FONTS}
    index = [line for line in (fonts / "fonts.dir").read_text().splitlines()
             if line.partition(" ")[0] in names]
    if len(index) != len(names):
        raise ValueError("The X.Org bitmap font index is incomplete")
    for name in sorted(names):
        shutil.copyfile(fonts / name, staging / "fonts" / name)
    (staging / "fonts/fonts.dir").write_text(f"{len(index)}\n" + "\n".join(index) + "\n")
    (staging / "fonts/fonts.alias").write_text("FILE_NAMES_ALIASES\n"
        "fixed -misc-fixed-medium-r-semicondensed--13-120-75-75-c-60-iso10646-1\n")
    print("Staged:", ", ".join(sorted(name for _, name in copied)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--xvfb", type=Path, required=True)
    parser.add_argument("--output", type=Path, default=ROOT / "runtime.tar.gz")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temporary:
        stage(args.prefix.resolve(), args.xvfb.resolve(), temporary)
        with tarfile.open(args.output, "w:gz") as archive:
            for directory in ("bin", "lib", "keyboard", "fonts"):
                archive.add(Path(temporary) / directory, arcname=directory)


if __name__ == "__main__":
    main()
