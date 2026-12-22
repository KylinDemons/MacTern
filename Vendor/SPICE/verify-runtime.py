"""Check the architectures, deployment targets, and dependencies of the SPICE runtime."""

from pathlib import Path
import re
import subprocess
import sys


ARCHITECTURES = {"arm64", "x86_64"}
MAXIMUM_MINIMUM_OS = (14, 0, 0)


def run(tool, *args):
    return subprocess.check_output([f"/usr/bin/{tool}", *args], text=True)


def verify(frameworks):
    bridge = frameworks / "libMacTernSPICE.dylib"
    if not bridge.is_file():
        raise ValueError(f"Missing SPICE bridge at {bridge}")
    binaries = sorted(frameworks.glob("*.dylib"))
    binaries.extend(path / path.stem for path in sorted(frameworks.glob("*.framework")))
    for binary in binaries:
        if set(run("lipo", "-archs", binary).split()) != ARCHITECTURES:
            raise ValueError(f"Expected Universal 2 binary at {binary}")
        for arch in sorted(ARCHITECTURES):
            version = run("vtool", "-arch", arch, "-show-build", binary)
            minimum = re.search(r"^\s*(?:minos|version) (\d+\.\d+(?:\.\d+)?)\s*$", version, re.M)
            if not minimum or tuple(map(int, minimum[1].split("."))) > MAXIMUM_MINIMUM_OS:
                raise ValueError(f"{binary.name} ({arch}) must support macOS 14.0")
            if "platform MACOS" not in version and "LC_VERSION_MIN_MACOSX" not in version:
                raise ValueError(f"{binary.name} ({arch}) must target macOS")
            for line in run("otool", "-arch", arch, "-L", binary).splitlines()[1:]:
                dependency = line.strip().split(" (", 1)[0]
                if dependency.startswith(("/usr/lib/", "/System/Library/")):
                    continue
                if dependency.startswith("@rpath/") and (frameworks / dependency[7:]).is_file():
                    continue
                raise ValueError(f"{binary.name} ({arch}) has an unresolved dependency: {dependency}")
    print(f"Verified {len(binaries)} Universal 2 SPICE binaries for macOS 14.0 and later.")


if __name__ == "__main__":
    try:
        verify(Path(sys.argv[1]))
    except (OSError, subprocess.CalledProcessError, ValueError) as error:
        sys.exit(f"error: {error}")
