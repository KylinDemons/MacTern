# MacTern SPICE console

MacTern loads CocoaSpice in-process. SwiftPM builds the bridge, input mapping, viewer configuration parser, and AppKit window. CocoaSpice renders the SPICE display with Metal. The public release includes an arm64 and x86_64 runtime for macOS 14 and later.

## Preparing a release

Install Xcode's **Metal Toolchain** component. Use matching `Sysroot-macos-arm64` and `Sysroot-macos-x86_64` archives from the [same UTM build](https://github.com/utmapp/UTM/actions/runs/47931558470). The 0.2.1 build used UTM commit `2718aa6ebe6c3d34f0cf86643b9500650633c361`. Verify the GitHub Actions artifact digests before extracting their `sysroot.tgz` files. The build requires each sysroot's `Frameworks` and `lib/gstreamer-1.0` directories.

Download [OpenSSL 3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10). The build script verifies the source archive checksum. Run from the repository root.

```sh
bash Vendor/SPICE/build-openssl.sh /path/to/openssl-3.5.10.tar.gz .build/mactern-spice/openssl
bash Vendor/SPICE/prepare-runtime.sh /path/to/sysroot-macOS-arm64 /path/to/sysroot-macOS-x86_64
MACTERN_SPARKLE_BIN=/path/to/Sparkle/bin ./scripts/package-dmg.sh
```

The release build signs the runtime inside the app before creating and signing the update DMG. Publish the `MacTern-<version>-SPICE-Source.tar.gz` archive alongside the DMG. It contains the native dependencies, their exact source versions, the UTM patches and build recipes, and the MacTern bridge sources. The bundled SPICE license directory points recipients to this archive.

## Local development

The shared Debug scheme uses the prepared Universal runtime when present. For local Apple Silicon development, you can also prepare the smaller, single-architecture runtime using the pinned SpiceMac sysroot.

```sh
bash Vendor/SPICE/prepare-debug-runtime.sh
xcodebuild -project MacTern.xcodeproj -scheme MacTern -configuration Debug -destination 'platform=macOS' build
```

The shared Debug scheme embeds and signs the runtime in the default DerivedData product. Run the preparation script again after changing the SPICE runtime sources.

## Connecting

Double-click a fresh Proxmox `.vv` when MacTern is its assigned viewer, or use **Open With → MacTern**. From the app, choose **File → Open SPICE Console…** or press **⌘O**, then open a `.vv` file or enter a SPICE address. Proxmox connections use the proxy, TLS trust settings, and ticket in the `.vv` file.

Each console has a **Send Keys** menu for Ctrl+Alt+Delete, Ctrl+Alt+Backspace, Ctrl+Alt+Insert, Ctrl+Alt+F1 through F12, Alt+Tab, Alt+F4, and Ctrl+C. The **Display Scale** menu offers zoom in and out, actual size, and fit to window. Fixed scale is limited by the available window space, and the guest resolution stays the same. Use **⌘+**, **⌘−**, **⌘0**, and **⌘9** for these four actions. The full-screen toolbar button and **⌃⌘F** toggle native macOS full screen.

Use the **SPICE Files** toolbar menu to share one Mac folder read-only for the current connection. Enable **Folder Sharing** under **SPICE Enhancements** on the PVE VM and run `spice-webdavd` in the guest. In the guest file manager, open `dav://127.0.0.1:9843`. The menu can replace or stop the share. A disconnect also removes it.

Drag regular files from Finder onto the guest display or choose **Send Files to Guest…**. The SPICE guest agent receives them in its configured destination directory. The **SPICE Files** menu shows the result and can cancel an active transfer.

[Pinned SpiceMac source](https://github.com/Ching367436/spice-mac/tree/df9073f5a941a6f6954663708439c068dcceed94) · [CocoaSpice](https://github.com/utmapp/CocoaSpice)
