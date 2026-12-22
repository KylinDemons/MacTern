// swift-tools-version:5.9
import PackageDescription

let frameworks = [
    "glib-2.0.0", "gobject-2.0.0", "gio-2.0.0", "gmodule-2.0.0",
    "spice-client-glib-2.0.8", "gstreamer-1.0.0", "gstbase-1.0.0", "gstapp-1.0.0",
    "gstaudio-1.0.0", "gstvideo-1.0.0", "gstpbutils-1.0.0", "jpeg.62", "intl.8", "phodav-3.0.0", "soup-3.0.0",
    "CoreAudio", "AudioToolbox", "AudioUnit", "CoreMedia", "CoreVideo", "VideoToolbox",
]
let plugins = [
    "adder", "app", "audioconvert", "audiorate", "audioresample", "audiotestsrc", "autodetect",
    "coreelements", "gio", "jpeg", "osxaudio", "playback", "typefindfunctions", "videoconvert",
    "videofilter", "videorate", "videoscale", "videotestsrc", "volume",
]
var flags = ["-F", "Frameworks"]
for framework in frameworks { flags += ["-framework", framework] }
for plugin in plugins { flags += ["-Xlinker", "Frameworks/gstreamer-1.0/libgst\(plugin).a"] }
flags += ["-Xlinker", "-rpath", "-Xlinker", "@loader_path"]

let package = Package(
    name: "MacTernSPICE",
    platforms: [.macOS(.v14)],
    products: [.library(name: "MacTernSPICE", type: .dynamic, targets: ["MacTernSPICE"])],
    dependencies: [
        .package(path: "Packages/DisplayScale"),
        .package(path: "Packages/SpiceInputMap"),
        .package(path: "Packages/VVConfig"),
        .package(path: "ThirdParty/CocoaSpice"),
    ],
    targets: [
        .target(name: "MacTernSPICE", dependencies: [
            .product(name: "CocoaSpiceNoUsb", package: "CocoaSpice"),
            .product(name: "CocoaSpiceRenderer", package: "CocoaSpice"),
            .product(name: "DisplayScale", package: "DisplayScale"),
            .product(name: "SpiceInputMap", package: "SpiceInputMap"),
            .product(name: "VVConfig", package: "VVConfig"),
        ], linkerSettings: [.unsafeFlags(flags)])
    ]
)
