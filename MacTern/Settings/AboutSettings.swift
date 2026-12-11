import AppKit
import SwiftUI

@MainActor
final class AboutWindowController {
    private final class AboutWindow: NSWindow {
        override func cancelOperation(_ sender: Any?) {
            close()
        }
    }

    private var window: AboutWindow?

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let window, window.isVisible || window.isMiniaturized else { return }
        window.close()
    }

    private func makeWindow() -> AboutWindow {
        let window = AboutWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isExcludedFromWindowsMenu = true
        let controller = NSHostingController(rootView: AboutWindowView())
        window.contentViewController = controller
        window.setContentSize(controller.view.fittingSize)
        return window
    }
}

private struct AboutWindowView: View {
    var body: some View {
        AboutIdentityView()
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.top, 34)
            .padding(.bottom, 26)
            .frame(width: 410)
    }
}

private struct AboutIdentityView: View {
    @Environment(\.colorScheme) private var colorScheme

    private var appName: String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? "MacTern"
    }

    private var versionText: String? {
        let info = Bundle.main.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch (shortVersion?.isEmpty == false ? shortVersion : nil, build?.isEmpty == false ? build : nil) {
        case let (.some(version), .some(build)):
            return String(localized: "Version \(version) (\(build))")
        case let (.some(version), .none):
            return String(localized: "Version \(version)")
        default:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            let _ = colorScheme
            Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            Text(verbatim: appName)
                .font(.title2.bold())
                .padding(.top, 10)

            if let versionText {
                Text(versionText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 4)
            }

            Text("A native macOS terminal, remote host manager, and network toolkit.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
        }
    }
}

struct AboutSettings: View {
    private static let developerURL = URL(string: "https://github.com/KylinDemons")!

    @State private var showsCopyrightNotices = false

    var body: some View {
        Section {
            AboutIdentityView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }

        Section {
            LabeledContent("Developer") {
                Link(destination: Self.developerURL) {
                    Text(verbatim: "KylinDemons")
                }
                .foregroundStyle(.appAccent)
                .help(Self.developerURL.absoluteString)
            }

            LabeledContent("Copyright Notices") {
                Button("Show") {
                    showsCopyrightNotices = true
                }
            }
        } footer: {
            Text("MacTern is developed and maintained by KylinDemons. It includes open-source software for terminal emulation, remote connections, X11 forwarding, network testing, file tools, and themes; see “Copyright Notices” for their licenses.")
        }
        .sheet(isPresented: $showsCopyrightNotices) {
            CopyrightNoticesSheet()
        }
    }
}

private struct OpenSourceNotice: Identifiable, Hashable {
    enum LicenseSource {
        case bundledFile(String)
        case remoteShellSections([String], includeCorrespondingSourceNote: Bool = false)
        case x11AllExceptFreeType
        case x11FreeType
    }

    let id: String
    let name: String
    let version: String?
    let summary: LocalizedStringResource
    let licenseSummary: String
    let source: LicenseSource

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    func loadLicenseText() -> String {
        let unavailable = String(localized: "License text is unavailable in this build.")
        let loaded: String? = switch source {
        case let .bundledFile(resourceName):
            loadUTF8(url: Bundle.main.url(forResource: resourceName, withExtension: "txt"))
        case let .remoteShellSections(sections, includeCorrespondingSourceNote):
            loadRemoteShellLicense(sections: sections, includeCorrespondingSourceNote: includeCorrespondingSourceNote)
        case .x11AllExceptFreeType:
            loadX11License(freeTypeOnly: false)
        case .x11FreeType:
            loadX11License(freeTypeOnly: true)
        }
        let trimmed = loaded?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed! : unavailable
    }

    private func loadUTF8(url: URL?) -> String? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func loadRemoteShellLicense(sections: [String], includeCorrespondingSourceNote: Bool) -> String? {
        let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt", subdirectory: "RemoteShell")
        guard let fullText = loadUTF8(url: url) else { return nil }

        let parsed = parseRemoteShellSections(fullText)
        let blocks = sections.compactMap { section -> String? in
            guard let body = parsed[section]?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty else {
                return nil
            }
            return sections.count > 1 ? "--- \(section) ---\n\n\(body)" : body
        }
        guard !blocks.isEmpty else { return nil }

        let joined = blocks.joined(separator: "\n\n")
        if includeCorrespondingSourceNote {
            return "Corresponding source and build instructions are included in Contents/Resources/RemoteShell/CorrespondingSource.tar.\n\n\(joined)"
        }
        return joined
    }

    private func parseRemoteShellSections(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var currentTitle: String?
        var currentLines: [Substring] = []

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("--- "), line.hasSuffix(" ---"), line.count > 8 {
                if let title = currentTitle {
                    result[title] = currentLines.joined(separator: "\n")
                }
                let start = line.index(line.startIndex, offsetBy: 4)
                let end = line.index(line.endIndex, offsetBy: -4)
                currentTitle = String(line[start..<end])
                currentLines.removeAll(keepingCapacity: true)
            } else if currentTitle != nil {
                currentLines.append(line)
            }
        }
        if let title = currentTitle {
            result[title] = currentLines.joined(separator: "\n")
        }
        return result
    }

    private func loadX11License(freeTypeOnly: Bool) -> String? {
        let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt", subdirectory: "X11")
        guard let fullText = loadUTF8(url: url) else { return nil }

        let startMarker = "freetype\n========"
        let endMarker = "--- end of FTL.TXT ---"
        guard let startRange = fullText.range(of: startMarker),
              let endRange = fullText.range(of: endMarker, range: startRange.upperBound..<fullText.endIndex) else {
            return freeTypeOnly ? nil : fullText
        }

        if freeTypeOnly {
            let block = fullText[startRange.lowerBound..<endRange.upperBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return "This product includes software developed by the FreeType Project.\n\n\(block)"
        }

        let before = fullText[..<startRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let after = fullText[endRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if before.isEmpty { return after }
        if after.isEmpty { return before }
        return "\(before)\n\n\(after)"
    }

    static let all: [OpenSourceNotice] = [
        OpenSourceNotice(
            id: "ghostty",
            name: "Ghostty",
            version: "libghostty-vt 1.0.2",
            summary: "Terminal emulation engine",
            licenseSummary: "MIT",
            source: .bundledFile("Ghostty-LICENSE")
        ),
        OpenSourceNotice(
            id: "ghostty-themes",
            name: "Ghostty Terminal Themes",
            version: "Ghostty 1.4.0 (86a776d)",
            summary: "Built-in terminal color themes (iTerm2-Color-Schemes)",
            licenseSummary: "MIT, Apache 2.0, CC0 1.0",
            source: .bundledFile("GhosttyThemes-LICENSE")
        ),
        OpenSourceNotice(
            id: "openssh",
            name: "OpenSSH",
            version: "10.6p2",
            summary: "SSH, SCP, SFTP, and key generation tools",
            licenseSummary: "BSD",
            source: .remoteShellSections(["OpenSSH"])
        ),
        OpenSourceNotice(
            id: "libressl",
            name: "LibreSSL",
            version: "4.4.1",
            summary: "Cryptography for bundled OpenSSH",
            licenseSummary: "ISC, OpenSSL / SSLeay",
            source: .remoteShellSections(["LibreSSL"])
        ),
        OpenSourceNotice(
            id: "mosh",
            name: "Mosh",
            version: "1.4.0",
            summary: "Mobile shell client",
            licenseSummary: "GPL 3.0",
            source: .remoteShellSections(["Mosh"], includeCorrespondingSourceNote: true)
        ),
        OpenSourceNotice(
            id: "protobuf",
            name: "Protocol Buffers",
            version: "36.2",
            summary: "Serialization library for Mosh",
            licenseSummary: "BSD 3-Clause, with utf8_range’s MIT",
            source: .remoteShellSections(["Protocol Buffers", "utf8_range"])
        ),
        OpenSourceNotice(
            id: "abseil",
            name: "Abseil",
            version: "20260817.0",
            summary: "C++ library for Protocol Buffers and Mosh",
            licenseSummary: "Apache 2.0",
            source: .remoteShellSections(["Abseil"])
        ),
        OpenSourceNotice(
            id: "iperf3",
            name: "iperf3",
            version: "3.22.1",
            summary: "Network bandwidth testing tool",
            licenseSummary: "BSD 3-Clause, MIT, NCSA",
            source: .bundledFile("iperf3-LICENSE")
        ),
        OpenSourceNotice(
            id: "xorg",
            name: "X.Org X11",
            version: "XQuartz 2.8.6",
            summary: "X11 forwarding display server, tools, libraries, and bitmap fonts",
            licenseSummary: "MIT / X11, BSD, Public Domain",
            source: .x11AllExceptFreeType
        ),
        OpenSourceNotice(
            id: "freetype",
            name: "FreeType",
            version: "XQuartz 2.8.6",
            summary: "Font rendering library for bundled X11",
            licenseSummary: "FreeType License",
            source: .x11FreeType
        ),
        OpenSourceNotice(
            id: "yams",
            name: "Yams",
            version: "6.3.0",
            summary: "YAML parser for Docker Compose tools (includes libyaml)",
            licenseSummary: "MIT",
            source: .bundledFile("Yams-LICENSE")
        ),
        OpenSourceNotice(
            id: "atom-file-icons",
            name: "Atom File Icons",
            version: "d2ead27",
            summary: "File browser icons and icon fonts",
            licenseSummary: "MIT, ISC, SIL OFL 1.1",
            source: .bundledFile("AtomFileIcons-LICENSE")
        ),
        OpenSourceNotice(
            id: "tinysha3",
            name: "TinySHA3",
            version: nil,
            summary: "SHA-3 hashing for File Checksum",
            licenseSummary: "MIT",
            source: .bundledFile("TinySHA3-LICENSE")
        ),
        OpenSourceNotice(
            id: "blake2",
            name: "BLAKE2",
            version: nil,
            summary: "BLAKE2s and BLAKE2sp hashing for File Checksum",
            licenseSummary: "CC0 1.0 / OpenSSL / Apache 2.0",
            source: .bundledFile("BLAKE2-LICENSE")
        )
    ]
}

private struct CopyrightNoticesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selectedNotice: OpenSourceNotice?
    @State private var licenseText = ""
    @State private var hoveredID: String?
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            if let notice = selectedNotice {
                detailHeader(for: notice)
                Divider()
                LicenseTextView(text: licenseText)
            } else {
                listHeader
                Divider()
                noticeList
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .appAccentTint()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 480, height: 500)
    }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Copyright Notices")
                .font(.title3.weight(.semibold))
            Text("MacTern includes the following open-source software. Select an item to read its license.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private var noticeList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(OpenSourceNotice.all.enumerated()), id: \.element.id) { index, notice in
                    if index > 0 {
                        Divider()
                    }
                    Button {
                        select(notice)
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(verbatim: notice.name)
                                        .font(.headline)
                                    if let version = notice.version {
                                        Text(verbatim: version)
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(notice.summary)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(verbatim: notice.licenseSummary)
                                    .font(.subheadline)
                                    .foregroundStyle(.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(hoveredID == notice.id ? Color.primary.opacity(0.05) : .clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredID = hovering ? notice.id : (hoveredID == notice.id ? nil : hoveredID)
                    }
                }
            }
        }
    }

    private func detailHeader(for notice: OpenSourceNotice) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                selectedNotice = nil
                copied = false
            } label: {
                Label("Back", systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Back")
            .keyboardShortcut(.cancelAction)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: notice.name)
                        .font(.headline)
                    if let version = notice.version {
                        Text(verbatim: version)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: notice.licenseSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(licenseText, forType: .string)
                copied = true
            }
            .controlSize(.small)
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func select(_ notice: OpenSourceNotice) {
        copied = false
        licenseText = notice.loadLicenseText()
        selectedNotice = notice
    }
}

private struct LicenseTextView: NSViewRepresentable {
    let text: String

    final class Coordinator {
        var text: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.drawsBackground = false
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize(for: .small), weight: .regular)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 18, height: 14)
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask.insert(.width)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, text != context.coordinator.text else { return }
        context.coordinator.text = text
        textView.string = text
        DispatchQueue.main.async { [weak textView] in
            textView?.scrollToBeginningOfDocument(nil)
        }
    }
}
