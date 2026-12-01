# MacTern X11 components

The Xcode build packages the checked-in Universal 2 runtime and compiles
`WindowBridge.c`. The resulting app looks for its helpers and libraries in
its own bundle. Users can run these components from a standard macOS account.

`Xvfb` is built from the X.Org server revision used by
[XQuartz 2.8.6](https://www.xquartz.org/releases/bare/XQuartz-2.8.6.html), with
the SECURITY extension enabled. The X.Org command-line tools, libraries,
headers, keyboard data, and bitmap fonts use the component versions listed
in that release. The XQuartz application and its window manager are outside
the runtime. This product includes software developed by the FreeType Project.

The runtime keeps the X server's filesystem lock when MacTern passes both
an explicit display number and the readiness pipe. That lock prevents
another X server from claiming the same local socket.

To update the runtime, use the verified upstream archives or an X.Org prefix
containing the same components. Install Meson, Ninja, and pkgconf in the build
environment, then run the following from the repository root.

```sh
sh Vendor/X11/build-server.sh "$xorg_prefix" "$build_directory"
python3 Vendor/X11/prepare-runtime.py --prefix "$xorg_prefix" --xvfb "$build_directory/Xvfb"
```

Update the copyright notices, vendored headers, and Xcode build file lists
if the component set changes. `prepare-runtime.py` rewrites the Mach-O load
paths and verifies that dependencies are bundled or supplied by macOS.
