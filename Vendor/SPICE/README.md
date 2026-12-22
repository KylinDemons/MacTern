# MacTern SPICE prototype

The Apple Silicon Debug prototype loads CocoaSpice in-process. It uses the pinned SpiceMac PVE-compatible fork and its checksummed native sysroot. SwiftPM builds the bridge, input mapping, viewer configuration parser, and AppKit window. CocoaSpice renders the SPICE display with Metal. Runtime files are staged under `.build/mactern-spice`.

Install Xcode's **Metal Toolchain** component before preparing the runtime. Run the following commands from the repository root.

```sh
bash Vendor/SPICE/prepare-debug-runtime.sh
xcodebuild -project MacTern.xcodeproj -scheme MacTern -configuration Debug -destination 'platform=macOS' build
```

When the SPICE runtime has been prepared, the shared Debug scheme embeds and signs it in the default DerivedData product before the normal Debug installation. The product registers as a `.vv` viewer in Launch Services. Run the preparation script again after changing the SPICE runtime sources. Double-click a fresh `.vv` when MacTern is its assigned viewer, or use **Open With → MacTern**. From the app, choose **File → Open SPICE Console…** or press **⌘O**, then open a `.vv` file or enter a SPICE address.

Each console has a **Send Keys** menu for Ctrl+Alt+Delete, Ctrl+Alt+Backspace, Ctrl+Alt+Insert, Ctrl+Alt+F1 through F12, Alt+Tab, Alt+F4, and Ctrl+C. The **Display Scale** menu offers zoom in and out, actual size, and fit to window. Fixed scale is limited by the available window space, and the guest resolution stays the same. Use **⌘+**, **⌘−**, **⌘0**, and **⌘9** for these four actions. The full-screen toolbar button and **⌃⌘F** toggle native macOS full screen.

Use the **SPICE Files** toolbar menu to share one Mac folder read-only for the current connection. Enable **Folder Sharing** under **SPICE Enhancements** on the PVE VM and run `spice-webdavd` in the guest. In the guest file manager, open `dav://127.0.0.1:9843`. The menu can replace or stop the share. A disconnect also removes it.

Drag regular files from Finder onto the guest display or choose **Send Files to Guest…**. The SPICE guest agent receives them in its configured destination directory. The **SPICE Files** menu shows the result and can cancel an active transfer.

The PVE prototype requires an HTTP proxy URL and an authenticated SPICE TLS session, including a CA and certificate subject. Runtime framework packaging and macOS 14/Intel verification for public releases are separate work. The test build includes upstream license notices in its resource bundle.

[Pinned SpiceMac source](https://github.com/Ching367436/spice-mac/tree/df9073f5a941a6f6954663708439c068dcceed94) · [CocoaSpice](https://github.com/utmapp/CocoaSpice)
