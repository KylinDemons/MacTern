import AppKit
import Darwin

@MainActor
enum SPICEConsole {
    private static let runtimeURL = Bundle.main.privateFrameworksURL?
        .appendingPathComponent("MacTernSPICE/libMacTernSPICE.dylib")
    private static var runtime: UnsafeMutableRawPointer?

    static var isInstalled: Bool {
        runtimeURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    static func show() {
        guard let symbol = runtimeSymbol("MacTernShowSPICEConsole") else { return }
        unsafeBitCast(symbol, to: (@convention(c) () -> Void).self)()
    }

    static func open(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "vv" else { return }
        guard let symbol = runtimeSymbol("MacTernOpenSPICEConsole") else { return }
        let openConsole = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>) -> Void).self)
        url.path.withCString { openConsole($0) }
    }

    private static func runtimeSymbol(_ name: String) -> UnsafeMutableRawPointer? {
        if runtime == nil, let runtimeURL {
            runtime = dlopen(runtimeURL.path, RTLD_NOW | RTLD_LOCAL)
        }
        guard let runtime, let symbol = dlsym(runtime, name) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "SPICE Runtime Unavailable")
            alert.informativeText = String(localized: "This build does not include a working SPICE runtime.")
            alert.runModal()
            return nil
        }
        return symbol
    }

    static func closeAll() {
        guard let runtime, let symbol = dlsym(runtime, "MacTernCloseSPICEConsoles") else { return }
        let closeConsoles = unsafeBitCast(symbol, to: (@convention(c) () -> Void).self)
        closeConsoles()
    }
}
