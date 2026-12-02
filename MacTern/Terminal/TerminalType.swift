enum TerminalType: String, CaseIterable {
    case vt100
    case xterm
    case xtermNew = "xterm-new"
    case xterm256Color = "xterm-256color"
    case ansi
    case rxvt
    case linux

    static let `default` = Self.xterm256Color

    var name: String { rawValue }
}
