import AppKit
import SwiftUI

struct LocalProcessLabel: View {
    let title: String
    let icon: NSImage?

    var body: some View {
        HStack(spacing: 6) {
            Color.clear
                .frame(width: 16, height: 16)
                .overlay {
                    if let icon {
                        Image(nsImage: icon).resizable().scaledToFit()
                    }
                }
                .accessibilityHidden(true)
            Text(title).lineLimit(1)
        }
        .help(title)
    }
}

extension NSWorkspace {
    @MainActor var runningApplicationsByPID: [pid_t: NSRunningApplication] {
        Dictionary(runningApplications.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
