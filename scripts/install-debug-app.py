import ctypes
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import sys
from tempfile import TemporaryDirectory


BUNDLE_IDENTIFIER = "com.mactern.MacTern"
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004


def bundle_identifier(app):
    with (app / "Contents" / "Info.plist").open("rb") as info:
        return plistlib.load(info).get("CFBundleIdentifier")


def embed_spice_if_prepared(app):
    root = Path(__file__).resolve().parent.parent
    spice_build = root / ".build/mactern-spice"
    runtime = spice_build / "universal/runtime"
    architectures = os.environ.get("ARCHS", platform.machine()).split()
    if not (runtime / "Frameworks/libMacTernSPICE.dylib").is_file() and architectures == ["arm64"]:
        runtime = spice_build / "runtime"
    if (runtime / "Frameworks/libMacTernSPICE.dylib").is_file():
        subprocess.run(["/bin/sh", root / "Vendor/SPICE/package-debug-runtime.sh", app, runtime], check=True)


def install():
    if os.environ.get("CONFIGURATION") != "Debug" or os.environ.get("ACTION") != "build":
        return

    source = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["FULL_PRODUCT_NAME"]
    destination = Path(os.environ.get("MACTERN_DEBUG_INSTALL_DIR") or "/Applications") / "MacTern.app"
    if source.resolve() == destination.resolve():
        raise ValueError(f"The build product and install destination are both {source}.")

    embed_spice_if_prepared(source)

    with TemporaryDirectory(prefix=".mactern-install-", dir=destination.parent) as directory:
        staged_app = Path(directory) / destination.name
        subprocess.run(["/usr/bin/ditto", source, staged_app], check=True)
        if bundle_identifier(staged_app) != BUNDLE_IDENTIFIER:
            raise ValueError(f"Unexpected bundle identifier in {source}.")
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", staged_app], check=True)

        if destination.is_symlink():
            raise ValueError(f"The install destination is a symbolic link: {destination}.")
        replacing = destination.exists()
        if replacing and bundle_identifier(destination) != BUNDLE_IDENTIFIER:
            raise ValueError(f"The install destination belongs to another app: {destination}.")

        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        rename.restype = ctypes.c_int
        # Swap the complete bundles in place. The old bundle is cleaned up with the staging directory.
        flags = RENAME_SWAP if replacing else RENAME_EXCL
        if rename(os.fsencode(staged_app), os.fsencode(destination), flags) != 0:
            error_number = ctypes.get_errno()
            raise OSError(error_number, os.strerror(error_number), destination)

    print(f"Installed {destination}")


if __name__ == "__main__":
    try:
        install()
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"error: MacTern Debug installation failed: {error}")
