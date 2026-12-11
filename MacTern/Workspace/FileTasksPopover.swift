import SwiftUI

struct FileTasksPopover: View {
    let tasks: [FileTaskCenter.Record]
    let isConnected: Bool
    let activity: String?
    let cancelActivity: () -> Void
    let pause: (UUID) -> Void
    let resume: (UUID) -> Void
    let cancel: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("File Tasks")
                .font(.headline)
            if tasks.isEmpty && activity == nil {
                Text("No file tasks yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if tasks.count + (activity == nil ? 0 : 1) <= 3 {
                rows
            } else {
                ScrollView {
                    rows.padding(.trailing, 4)
                }
                .frame(maxHeight: 310)
            }
        }
        .padding(16)
        .frame(width: 355)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let activity {
                HStack(spacing: 10) {
                    Text(verbatim: activity)
                        .font(.callout)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button("Cancel", action: cancelActivity)
                        .controlSize(.small)
                }
            }
            ForEach(tasks) { task in
                if activity != nil || task.id != tasks.first?.id { Divider() }
                row(task)
            }
        }
    }

    private func row(_ task: FileTaskCenter.Record) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(task.work.kind.title, systemImage: icon(for: task.work.kind))
                    .font(.callout.weight(.semibold))
                Spacer()
                status(task).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: task.work.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(task.work.name)
            if task.isActive || task.phase == .paused {
                HStack(spacing: 8) {
                    if let fraction = task.fraction {
                        ProgressView(value: fraction)
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if isConnected, !task.waitingForSSH {
                        ProgressView().progressViewStyle(.linear)
                    } else {
                        ProgressView(value: 0)
                    }
                }
                .appAccentTint()
                .controlSize(.small)
                .accessibilityLabel(task.work.transfer == nil ? Text("Estimated Task Progress") : Text("Transfer Progress"))
            }
            if task.work.transfer != nil, task.isActive || task.phase == .paused {
                HStack(spacing: 8) {
                    Text(byteStatus(task))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if task.phase == .paused {
                        Button(task.requiresRestart ? "Restart Transfer" : "Resume Transfer") { resume(task.id) }
                            .disabled(!isConnected)
                    } else {
                        Button("Pause Transfer") { pause(task.id) }
                    }
                    Button("Cancel") { cancel(task.id) }
                }
                .controlSize(.small)
            }
            if !task.detail.isEmpty {
                Text(verbatim: task.detail)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private func status(_ task: FileTaskCenter.Record) -> Text {
        if task.isActive, !isConnected || task.waitingForSSH { return Text("Waiting for SSH") }
        switch task.phase {
        case .preparing: return Text("Preparing…")
        case .running:
            return task.work.transfer == nil ? Text("\(task.processed) of \(task.work.total) processed") : Text("Transferring…")
        case .paused: return task.waitingForSSH && !isConnected ? Text("Waiting for SSH") : Text("Paused")
        case .discarding: return isConnected ? Text("Cleaning Up…") : Text("Waiting for SSH")
        case .cancelled: return Text("Cancelled")
        case .finished: return Text("Completed")
        case .failed:
            return task.processed == 0 ? Text("Failed") : Text("Completed \(task.processed) of \(task.work.total) items.")
        }
    }

    private func byteStatus(_ task: FileTaskCenter.Record) -> String {
        let bytes = FileWorkspace.formattedFileSize(task.transferredBytes)
        guard let total = task.totalBytes else { return bytes }
        return bytes + " / " + FileWorkspace.formattedFileSize(total)
    }

    private func icon(for kind: RemoteFileTaskKind) -> String {
        switch kind {
        case .copy: "doc.on.doc"
        case .move: "folder.badge.arrow.forward"
        case .compress: "archivebox"
        case .extract: "tray.and.arrow.up"
        case .upload: "arrow.up.document"
        case .download: "arrow.down.document"
        }
    }
}
